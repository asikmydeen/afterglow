// FFmpeg is optional. Only these self-contained audio containers enter the subprocess path.
#include <sys/stat.h>
#include <signal.h>
#include <unistd.h>

static NSString *inputDemuxer(NSString *file) {
    NSString *ext = file.pathExtension.lowercaseString;
    static NSDictionary *formats;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formats = [@{@"wma": @"asf", @"wv": @"wv", @"ape": @"ape",
                     @"ogg": @"ogg", @"oga": @"ogg", @"opus": @"ogg"} copy];
    });
    return ext ? formats[ext] : nil;
}

static NSString *codecTool(NSString *name) {
    NSFileManager *fs = NSFileManager.defaultManager;
    NSMutableArray *dirs = [NSMutableArray arrayWithArray:@[@"/opt/homebrew/bin", @"/usr/local/bin", @"/opt/local/bin"]];
    [dirs addObjectsFromArray:[NSProcessInfo.processInfo.environment[@"PATH"] componentsSeparatedByString:@":"] ?: @[]];
    for (NSString *dir in dirs) {
        if (!dir.isAbsolutePath) continue;
        NSString *file = [dir stringByAppendingPathComponent:name];
        if ([fs isExecutableFileAtPath:file]) return file;
    }
    return nil;
}

// A subprocess writes only inside a new 0700 directory. If the app exits while its
// audio queue is stopping, unlink outstanding temp files before the process ends.
static NSMutableSet *codecDirectories;
static void cleanupCodecDirectories(void) {
    @autoreleasepool {
        @synchronized (codecDirectories) {
            for (NSString *dir in codecDirectories) [NSFileManager.defaultManager removeItemAtPath:dir error:NULL];
        }
    }
}

static NSString *codecScratch(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        codecDirectories = [[NSMutableSet alloc] init];
        atexit(cleanupCodecDirectories);
    });
    NSString *template = [NSTemporaryDirectory() stringByAppendingPathComponent:@"afterglow-codec-XXXXXX"];
    char *bytes = strdup(template.fileSystemRepresentation);
    if (!bytes) return nil;
    NSString *result = mkdtemp(bytes) ? [NSFileManager.defaultManager stringWithFileSystemRepresentation:bytes length:strlen(bytes)] : nil;
    free(bytes);
    if (result) { @synchronized (codecDirectories) { [codecDirectories addObject:result]; } }
    return result;
}

static void removeCodecScratch(NSString *directory) {
    if (!directory) return;
    @synchronized (codecDirectories) {
        [NSFileManager.defaultManager removeItemAtPath:directory error:NULL];
        [codecDirectories removeObject:directory];
    }
}

static NSError *codecError(NSString *description) {
    return [NSError errorWithDomain:@"Afterglow.Audio" code:1 userInfo:@{NSLocalizedDescriptionKey: description}];
}

static NSArray *codecInput(NSString *file) {
    struct stat st;
    NSString *format = inputDemuxer(file);
    if (!format || !file.isAbsolutePath || stat(file.fileSystemRepresentation, &st) || !S_ISREG(st.st_mode)) return nil;
    return @[@"-v", @"error", @"-protocol_whitelist", @"file", @"-format_whitelist", format, @"-f", format, @"-i", file];
}

static BOOL runCodec(NSString *tool, NSArray *arguments, NSFileHandle *output, NSTimeInterval limit,
                     BOOL (^cancelled)(void), NSError **error) {
    NSTask *task = [[[NSTask alloc] init] autorelease];
    task.executableURL = [NSURL fileURLWithPath:tool];
    task.arguments = arguments;
    task.standardInput = NSFileHandle.fileHandleWithNullDevice;
    task.standardOutput = output ?: NSFileHandle.fileHandleWithNullDevice;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:error]) return NO;
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + limit;
    while (task.running) {
        BOOL canceled = cancelled && cancelled();
        if (canceled || NSProcessInfo.processInfo.systemUptime >= deadline) {
            [task terminate];
            for (int i = 0; i < 15 && task.running; i++) usleep(20000);
            if (task.running) kill(task.processIdentifier, SIGKILL);
            [task waitUntilExit];
            if (error) *error = codecError(canceled ? @"Audio preparation was canceled." : @"The external decoder timed out.");
            return NO;
        }
        usleep(20000);
    }
    if (task.terminationStatus == 0) return YES;
    if (error) *error = codecError(@"FFmpeg could not read the audio stream in this file.");
    return NO;
}

// One probed container is retained per import worker for duration, tags and artwork.
// Device, inode, length and modification time guard against reusing replaced files.
static NSDictionary *probeCodec(NSString *file, NSError **error) {
    NSArray *input = codecInput(file);
    if (!input) return nil;
    struct stat st;
    if (stat(file.fileSystemRepresentation, &st)) return nil;
    NSArray *key = @[file, @(st.st_dev), @(st.st_ino), @(st.st_size), @(st.st_mtimespec.tv_sec), @(st.st_mtimespec.tv_nsec)];
    NSMutableDictionary *cache = NSThread.currentThread.threadDictionary;
    if ([cache[@"AfterglowProbeKey"] isEqual:key]) return cache[@"AfterglowProbe"];
    NSString *probe = codecTool(@"ffprobe");
    if (!probe || !codecTool(@"ffmpeg")) {
        if (error) *error = codecError(@"This format requires FFmpeg with ffprobe. Install FFmpeg to play this file.");
        return nil;
    }
    NSString *scratch = codecScratch();
    if (!scratch) return nil;
    NSString *json = [scratch stringByAppendingPathComponent:@"probe.json"];
    [NSFileManager.defaultManager createFileAtPath:json contents:nil attributes:nil];
    NSFileHandle *dest = [NSFileHandle fileHandleForWritingAtPath:json];
    NSArray *args = [input arrayByAddingObjectsFromArray:@[@"-show_entries", @"format=duration:format_tags=title,artist,album,album_artist,albumartist,WM/AlbumArtist,track,tracknumber,disc,discnumber,genre,date,year,WM/Year,compilation,WM/IsCompilation:stream=index,codec_type,codec_name,duration:stream_tags=title,artist,album,album_artist,albumartist,track,tracknumber,disc,discnumber,genre,date,year,compilation:stream_disposition=attached_pic", @"-of", @"json"]];
    NSDictionary *info = nil;
    if (dest && runCodec(probe, args, dest, 30, nil, error)) {
        [dest closeFile];
        NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:json error:NULL];
        if ([attrs fileSize] <= 4 * 1024 * 1024) {
            NSData *bytes = [NSData dataWithContentsOfFile:json];
            id object = bytes ? [NSJSONSerialization JSONObjectWithData:bytes options:0 error:NULL] : nil;
            if ([object isKindOfClass:NSDictionary.class]) info = object;
        }
    } else { [dest closeFile]; }
    removeCodecScratch(scratch);
    if (info) { cache[@"AfterglowProbeKey"] = key; cache[@"AfterglowProbe"] = info; }
    return info;
}

static NSDictionary *audioStream(NSDictionary *info) {
    for (NSDictionary *stream in info[@"streams"]) if ([stream[@"codec_type"] isEqual:@"audio"]) return stream;
    return nil;
}

static double codecSeconds(NSDictionary *info) {
    NSDictionary *stream = audioStream(info);
    if (!stream || ![stream[@"codec_name"] length]) return 0;
    double seconds = [stream[@"duration"] doubleValue];
    if (!(seconds > 0)) seconds = [info[@"format"][@"duration"] doubleValue];
    return isfinite(seconds) && seconds > 0 ? seconds : 0;
}

static NSDictionary *codecTags(NSDictionary *info) {
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    for (NSDictionary *tags in @[info[@"format"][@"tags"] ?: @{}, audioStream(info)[@"tags"] ?: @{}]) {
        for (NSString *raw in tags) {
            NSString *key = raw.lowercaseString;
            if ([key isEqual:@"albumartist"] || [key isEqual:@"wm/albumartist"]) key = @"album_artist";
            if ([key isEqual:@"tracknumber"]) key = @"track";
            if ([key isEqual:@"discnumber"]) key = @"disc";
            if ([key isEqual:@"year"] || [key isEqual:@"wm/year"]) key = @"date";
            if ([key isEqual:@"wm/iscompilation"]) key = @"compilation";
            NSString *value = [tags[raw] isKindOfClass:NSString.class] ? [tags[raw] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : nil;
            if (value.length && !result[key]) result[key] = value;
        }
    }
    return result;
}

// `seconds` is how much of it, or 0 for all.
static NSString *decodedFile(NSString *original, NSString *scratch, int seconds, BOOL (^cancelled)(void), NSError **error) {
    NSArray *input = codecInput(original);
    NSString *bin = codecTool(@"ffmpeg");
    if (!input || !scratch) return nil;
    if (!bin) {
        if (error) *error = codecError(@"This format requires FFmpeg. Install FFmpeg to play this file.");
        return nil;
    }
    NSString *output = [scratch stringByAppendingPathComponent:@"playback.caf"];
    // A small file can hold hours of silence. A copy takes at most half of the free space; FFmpeg calls it a
    // success when it stops there, so its size tells.
    NSFileManager *files = NSFileManager.defaultManager;
    int64_t limit = [[files attributesOfFileSystemForPath:scratch error:NULL][NSFileSystemFreeSize] longLongValue] / 2;
    if (limit < 16 << 20) {
        if (error) *error = codecError(@"There is not enough free disk space to decode this file.");
        return nil;
    }
    NSArray *args = [input arrayByAddingObjectsFromArray:@[@"-nostdin", @"-map", @"0:a:0", @"-vn", @"-sn", @"-dn",
        @"-map_metadata", @"-1", @"-c:a", @"pcm_f32le", @"-fs", [NSString stringWithFormat:@"%lld", (long long)limit]]];
    if (seconds > 0) args = [args arrayByAddingObjectsFromArray:@[@"-t", [NSString stringWithFormat:@"%d", seconds], @"-ac", @"2", @"-ar", @"22050"]];
    args = [args arrayByAddingObjectsFromArray:@[@"-f", @"caf", output]];
    if (!runCodec(bin, args, nil, 1800, cancelled, error)) return nil;
    if ((int64_t)[[files attributesOfItemAtPath:output error:NULL] fileSize] > limit - (8 << 20)) {
        if (error) *error = codecError(@"This file is too long to decode with the free disk space.");
        return nil;
    }
    return output;
}

static NSData *codecPicture(NSString *file, NSDictionary *probe) {
    NSDictionary *picture = nil;
    for (NSDictionary *stream in probe[@"streams"]) {
        if ([stream[@"disposition"][@"attached_pic"] boolValue]) { picture = stream; break; }
    }
    if (!picture) return nil;
    NSArray *input = codecInput(file);
    NSString *bin = codecTool(@"ffmpeg");
    if (!input || !bin) return nil;
    NSString *scratch = codecScratch();
    if (!scratch) return nil;
    NSString *output = [scratch stringByAppendingPathComponent:@"art.bin"];
    NSArray *args = [input arrayByAddingObjectsFromArray:@[@"-nostdin", @"-map", [NSString stringWithFormat:@"0:%@", picture[@"index"]],
        @"-frames:v", @"1", @"-c:v", @"copy", @"-f", @"image2", output]];
    NSData *bytes = nil;
    if (runCodec(bin, args, nil, 30, nil, NULL) &&
        [[NSFileManager.defaultManager attributesOfItemAtPath:output error:NULL] fileSize] <= 16 * 1024 * 1024)
        bytes = [NSData dataWithContentsOfFile:output];
    removeCodecScratch(scratch);
    return bytes;
}

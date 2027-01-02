#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioFile.h>
#import <ImageIO/ImageIO.h>
#include <CommonCrypto/CommonDigest.h>
#include <fcntl.h>
#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#import <dispatch/dispatch.h>
#import "codec_fallback.inc"

static int64_t milliseconds(NSTimeInterval seconds) {
    return (int64_t)llround(seconds * 1000);
}

static int64_t fail(char *error, int64_t capacity, NSString *reason) {
    if (capacity > 0) snprintf(error, (size_t)capacity, "%s", reason.UTF8String ?: "The audio file could not be opened.");
    return -1;
}

static AVAudioPlayer *openFile(NSString *name, NSError **error) {
    if (!name.length) return nil;
    return [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:name] error:error];
}

int64_t afterglow_audio_duration(const char *path, char *error, int64_t capacity) {
    @autoreleasepool {
        NSError *why = nil;
        NSString *file = [NSString stringWithUTF8String:path];
        AVAudioPlayer *probe = openFile(file, &why);
        int64_t ms = isfinite(probe.duration) ? milliseconds(probe.duration) : 0;
        [probe release];
        if (ms <= 0 && inputDemuxer(file)) ms = milliseconds(codecSeconds(probeCodec(file, &why)));
        return ms > 0 ? ms : fail(error, capacity, why.localizedDescription ?: @"This file has no playable audio.");
    }
}

static NSString *tagValue(NSArray<AVMetadataItem *> *items, AVMetadataIdentifier identifier) {
    for (AVMetadataItem *item in [AVMetadataItem metadataItemsFromArray:items filteredByIdentifier:identifier]) {
        NSString *value = [item.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (value.length) return value;
    }
    return @"";
}

static NSURL *artworkDirectory(NSString *override, NSError **error) {
    NSFileManager *files = [NSFileManager defaultManager];
    NSURL *directory;
    if (override.length) {
        if (!override.isAbsolutePath) return nil;
        directory = [NSURL fileURLWithPath:override isDirectory:YES];
    } else {
        NSURL *support = [files URLForDirectory:NSApplicationSupportDirectory inDomain:NSUserDomainMask
                             appropriateForURL:nil create:YES error:error];
        directory = [support URLByAppendingPathComponent:@"Afterglow/Artwork" isDirectory:YES];
    }
    if (!directory || ![files createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:error]) return nil;
    return directory;
}

// Names describe the finished JPEG bytes. A replacement image produces its own file;
// simultaneous imports of the same image can only publish identical complete files.
static NSString *saveArtwork(NSData *jpeg, NSString *override, NSError **error) {
    NSURL *directory = artworkDirectory(override, error);
    if (!directory) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(jpeg.bytes, (CC_LONG)jpeg.length, digest);
    char name[sizeof digest * 2 + 5];
    static const char hex[] = "0123456789abcdef";
    for (size_t i = 0; i < sizeof digest; i++) {
        name[2 * i] = hex[digest[i] >> 4];
        name[2 * i + 1] = hex[digest[i] & 15];
    }
    memcpy(name + sizeof digest * 2, ".jpg", 5);
    NSURL *url = [directory URLByAppendingPathComponent:[NSString stringWithUTF8String:name]];
    NSData *existing = [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:NULL];
    if (![jpeg isEqualToData:existing] && ![jpeg writeToURL:url options:NSDataWritingAtomic error:error]) return nil;
    return url.path;
}

static NSData *coverJPEG(CGImageSourceRef source) {
    if (!source || !CGImageSourceGetCount(source)) return nil;
    NSDictionary *options = @{(id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                              (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                              (id)kCGImageSourceThumbnailMaxPixelSize: @640};
    CGImageRef image = CGImageSourceCreateThumbnailAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), (CFDictionaryRef)options);
    if (!image) return nil;
    NSMutableData *jpeg = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData((CFMutableDataRef)jpeg, CFSTR("public.jpeg"), 1, NULL);
    bool ok = false;
    if (destination) {
        CGColorRef white = CGColorGetConstantColor(kCGColorWhite);
        NSDictionary *settings = @{(id)kCGImageDestinationLossyCompressionQuality: @0.85,
                                   (id)kCGImageDestinationBackgroundColor: (id)white};
        CGImageDestinationAddImage(destination, image, (CFDictionaryRef)settings);
        ok = CGImageDestinationFinalize(destination);
        CFRelease(destination);
    }
    CGImageRelease(image);
    return ok ? jpeg : nil;
}

// Core Audio exposes the tag dictionary and embedded cover for containers that
// AVURLAsset does not fully describe, including FLAC.
static id audioFileProperty(NSURL *url, AudioFilePropertyID property) {
    AudioFileID file = NULL;
    if (AudioFileOpenURL((CFURLRef)url, kAudioFileReadPermission, 0, &file) != noErr) return nil;
    CFTypeRef value = NULL;
    UInt32 size = sizeof(value);
    OSStatus status = AudioFileGetProperty(file, property, &size, &value);
    AudioFileClose(file);
    return status == noErr ? [(id)value autorelease] : nil;
}

static NSData *artworkFromData(NSData *data) {
    if (![data isKindOfClass:NSData.class] || !data.length) return nil;
    CGImageSourceRef source = CGImageSourceCreateWithData((CFDataRef)data, NULL);
    if (!source) return nil;
    NSData *jpeg = coverJPEG(source);
    CFRelease(source);
    return jpeg;
}

static NSData *embeddedJPEG(NSURL *url) {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{AVURLAssetReferenceRestrictionsKey: @(AVAssetReferenceRestrictionForbidAll)}];
    NSArray *identifiers = @[AVMetadataCommonIdentifierArtwork, AVMetadataIdentifierID3MetadataAttachedPicture,
                             AVMetadataIdentifieriTunesMetadataCoverArt, AVMetadataIdentifierQuickTimeMetadataArtwork];
    for (AVMetadataIdentifier key in identifiers) {
        NSArray *metadata = [key isEqualToString:AVMetadataCommonIdentifierArtwork] ? asset.commonMetadata : asset.metadata;
        for (AVMetadataItem *item in [AVMetadataItem metadataItemsFromArray:metadata filteredByIdentifier:key]) {
            NSData *bytes = item.dataValue;
            if (!bytes && [item.value isKindOfClass:[NSDictionary class]]) bytes = ((NSDictionary *)item.value)[@"data"];
            NSData *jpeg = artworkFromData(bytes);
            if (jpeg) return jpeg;
        }
    }
    return artworkFromData(audioFileProperty(url, kAudioFilePropertyAlbumArtwork));
}

// Called on the import worker. Neither the selected file nor embedded metadata is touched by playback.
void afterglow_audio_cover(const char *path, bool embedded, const char *directory, void (*receive)(const char *, const char *)) {
    @autoreleasepool {
        NSString *filename = [NSString stringWithUTF8String:path];
        NSURL *url = filename.length ? [NSURL fileURLWithPath:filename] : nil;
        NSData *jpeg = nil;
        if (url && embedded) {
            jpeg = embeddedJPEG(url);
            if (!jpeg && inputDemuxer(filename)) {
                jpeg = artworkFromData(codecPicture(filename, probeCodec(filename, NULL)));
            }
        } else if (url) {
            CGImageSourceRef source = CGImageSourceCreateWithURL((CFURLRef)url, NULL);
            if (source) { jpeg = coverJPEG(source); CFRelease(source); }
        }
        NSError *error = nil;
        NSString *saved = jpeg ? saveArtwork(jpeg, [NSString stringWithUTF8String:directory], &error) : nil;
        NSString *why = jpeg ? (error.localizedDescription ?: @"Could not save the cover in Application Support.")
                             : @"Choose a readable image file.";
        receive(saved.UTF8String ?: "", saved ? "" : why.UTF8String);
    }
}

// AVURLAsset omits RIFF INFO. A mapped file lets us skip the sample data and read just the named chunks.
static uint32_t little32(const uint8_t *p) {
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static NSDictionary *waveTags(NSURL *file) {
    NSData *data = [NSData dataWithContentsOfURL:file options:NSDataReadingMappedAlways error:NULL];
    const uint8_t *bytes = data.bytes;
    size_t end = data.length;
    if (end < 12 || memcmp(bytes, "RIFF", 4) || memcmp(bytes + 8, "WAVE", 4)) return nil;
    NSMutableDictionary *tags = [NSMutableDictionary dictionary];
    for (size_t chunk = 12; end - chunk >= 8;) {
        size_t at = chunk + 8, n = little32(bytes + chunk + 4);
        if (n > end - at) break;
        if (n >= 4 && !memcmp(bytes + chunk, "LIST", 4) && !memcmp(bytes + at, "INFO", 4)) {
            size_t listEnd = at + n;
            for (size_t field = at + 4; listEnd - field >= 8;) {
                size_t body = field + 8, size = little32(bytes + field + 4);
                if (size > listEnd - body) break;
                NSString *key = nil;
                if (!memcmp(bytes + field, "INAM", 4)) key = @"title";
                if (!memcmp(bytes + field, "IART", 4)) key = @"artist";
                if (!memcmp(bytes + field, "IPRD", 4)) key = @"album";
                if (!memcmp(bytes + field, "ITRK", 4) || !memcmp(bytes + field, "IPRT", 4)) key = @"track";
                if (!memcmp(bytes + field, "IGNR", 4)) key = @"genre";
                if (!memcmp(bytes + field, "ICRD", 4)) key = @"date";
                if (key && size) {
                    size_t length = strnlen((const char *)(bytes + body), size);
                    NSString *text = [[[NSString alloc] initWithBytes:bytes + body length:length encoding:NSUTF8StringEncoding] autorelease];
                    if (!text) text = [[[NSString alloc] initWithBytes:bytes + body length:length encoding:NSISOLatin1StringEncoding] autorelease];
                    text = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                    if (text.length) tags[key] = text;
                }
                field = body + size;
                if ((size & 1) && field < listEnd) ++field;
            }
        }
        chunk = at + n;
        if ((n & 1) && chunk < end) ++chunk;
    }
    return tags;
}

static NSString *infoTag(NSDictionary *info, NSString *key) {
    id value = info[key];
    return [value isKindOfClass:NSString.class] ? [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : nil;
}

// The number a text begins with: "3/12" and "03" mean 3. A vinyl side such as "A1" gives none.
static int64_t leadingNumber(NSString *text) {
    long long number = 0;
    if (![text isKindOfClass:NSString.class] || ![[NSScanner scannerWithString:text] scanLongLong:&number]) return 0;
    return number > 0 && number < 1000000 ? number : 0;
}

static int64_t itemNumber(AVMetadataItem *item) {
    // iTunes stores the number and the total as big-endian 16-bit integers after two reserved bytes.
    NSData *data = item.dataValue;
    if ([item.keySpace isEqualToString:AVMetadataKeySpaceiTunes] && data.length >= 4) {
        const uint8_t *bytes = data.bytes;
        return bytes[2] << 8 | bytes[3];
    }
    return leadingNumber(item.stringValue);
}

static bool isWave(NSString *filename) {
    NSString *ext = filename.pathExtension.lowercaseString;
    return [ext isEqualToString:@"wav"] || [ext isEqualToString:@"wave"];
}

// The first four digits in a row: "2003-05-01" and "05/01/2003" mean 2003.
static int64_t yearOf(NSString *text) {
    if (![text isKindOfClass:NSString.class]) return 0;
    int64_t year = 0;
    int digits = 0;
    for (NSUInteger i = 0; i < text.length && digits < 4; i++) {
        unichar c = [text characterAtIndex:i];
        bool digit = c >= '0' && c <= '9';
        year = digit ? year * 10 + c - '0' : 0;
        digits = digit ? digits + 1 : 0;
    }
    return digits == 4 ? year : 0;
}

static bool isYes(NSString *text) {
    if (![text isKindOfClass:NSString.class]) return false;
    return leadingNumber(text) > 0 || [text caseInsensitiveCompare:@"true"] == NSOrderedSame || [text caseInsensitiveCompare:@"yes"] == NSOrderedSame;
}

static bool itemIsYes(AVMetadataItem *item) {
    NSData *data = item.dataValue;
    return item.stringValue ? isYes(item.stringValue) : data.length == 1 && *(const uint8_t *)data.bytes != 0;
}

// A crafted tag can have many megabytes, and then no list of the library fits into a reply any more.
static NSString *shortText(NSString *text, NSUInteger most) {
    return text.length <= most ? text : [text substringToIndex:[text rangeOfComposedCharacterSequenceAtIndex:most].location];
}
static NSString *shortTag(NSString *text) { return shortText(text, 1024); }

typedef void (*TagReceiver)(const char *title, const char *artist, const char *album, const char *albumArtist, const char *genre,
                            const char *composer, int64_t track, int64_t disc, int64_t year, bool compilation);

// Core Audio normalizes the common Vorbis fields. These are the ones that it leaves out, and those of the other containers.
// A TXXX frame, which FFmpeg writes for a compilation, has its name in the attributes.
static NSString *tagField(AVMetadataItem *item) {
    static NSDictionary *fields;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fields = [@{@"itsk/trkn": @"track", @"id3/trck": @"track", @"id3/trk": @"track", @"vorb/tracknumber": @"track",
                    @"itsk/disk": @"disc", @"id3/tpos": @"disc", @"id3/tpa": @"disc", @"vorb/discnumber": @"disc",
                    @"itsk/aart": @"albumArtist", @"id3/tpe2": @"albumArtist", @"id3/tp2": @"albumArtist", @"vorb/albumartist": @"albumArtist",
                    @"vorb/album_artist": @"albumArtist", @"vorb/album%20artist": @"albumArtist",
                    @"itsk/%a9gen": @"genre", @"id3/tcon": @"genre", @"id3/tco": @"genre", @"vorb/genre": @"genre",
                    @"itsk/%a9wrt": @"composer", @"id3/tcom": @"composer", @"id3/tcm": @"composer", @"vorb/composer": @"composer",
                    @"itsk/%a9day": @"date", @"id3/tdrc": @"date", @"id3/tyer": @"date", @"id3/tye": @"date", @"vorb/date": @"date", @"vorb/year": @"date",
                    @"id3/tdrl": @"released", @"itsk/cpil": @"compilation", @"id3/tcmp": @"compilation", @"id3/tcp": @"compilation",
                    @"vorb/compilation": @"compilation"} copy];
    });
    NSString *name = item.identifier.lowercaseString ?: @"";
    if ([name isEqualToString:@"id3/txxx"] || [name isEqualToString:@"id3/txx"]) {
        id info = item.extraAttributes[AVMetadataExtraAttributeInfoKey];
        return [info isKindOfClass:NSString.class] && [@[@"compilation", @"tcmp"] containsObject:[info lowercaseString]] ? @"compilation" : nil;
    }
    return fields[name];
}

// Saanru copies the UTF-8 views inside this synchronous callback, which gets "" and 0 for what the file does not say.
// Returns 0, or 1 without a call when no file can be opened, or 2 when its format needs FFmpeg and that could not read it.
// Safe to call from several threads.
int64_t afterglow_audio_tags(const char *path, TagReceiver receive) {
    @autoreleasepool {
        struct stat st;
        if (stat(path, &st) || !S_ISREG(st.st_mode)) return 1;
        int descriptor = open(path, O_RDONLY | O_CLOEXEC);
        if (descriptor < 0) return 1;
        close(descriptor);
        NSString *filename = [NSString stringWithUTF8String:path];
        NSURL *file = [NSURL fileURLWithPath:filename];
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:file options:@{AVURLAssetReferenceRestrictionsKey: @(AVAssetReferenceRestrictionForbidAll)}];
        NSArray<AVMetadataItem *> *common = asset.commonMetadata;
        NSString *title = tagValue(common, AVMetadataCommonIdentifierTitle);
        NSString *artist = tagValue(common, AVMetadataCommonIdentifierArtist);
        NSString *album = tagValue(common, AVMetadataCommonIdentifierAlbumName);
        // There is no common identifier for the composer: it comes from the keys of each container, and the fallbacks below.
        NSString *albumArtist = nil, *genre = nil, *composer = nil;
        int64_t track = 0, disc = 0, year = 0, released = 0;
        bool compilation = false;
        for (AVMetadataItem *item in asset.metadata) {
            NSString *field = tagField(item);
            if (!field) continue;
            NSString *text = [item.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if ([field isEqual:@"track"] && !track) track = itemNumber(item);
            else if ([field isEqual:@"disc"] && !disc) disc = itemNumber(item);
            else if ([field isEqual:@"albumArtist"] && !albumArtist.length) albumArtist = text;
            else if ([field isEqual:@"genre"] && !genre.length) genre = text;
            else if ([field isEqual:@"composer"] && !composer.length) composer = text;
            else if ([field isEqual:@"date"] && !year) year = yearOf(text);
            else if ([field isEqual:@"released"] && !released) released = yearOf(text);
            else if ([field isEqual:@"compilation"] && itemIsYes(item)) compilation = true;
        }
        if (!year) year = released;
        if (isWave(filename)) {
            NSDictionary *info = waveTags(file);
            if (!title.length) title = info[@"title"];
            if (!artist.length) artist = info[@"artist"];
            if (!album.length) album = info[@"album"];
            if (!genre.length) genre = info[@"genre"];
            if (!composer.length) composer = info[@"composer"];
            if (!track) track = leadingNumber(info[@"track"]);
            if (!year) year = yearOf(info[@"date"]);
        }
        if (!title.length || !artist.length || !album.length || !albumArtist.length || !genre.length || !year) {
            NSDictionary *info = audioFileProperty(file, kAudioFilePropertyInfoDictionary);
            if (!title.length) title = infoTag(info, @"title");
            if (!artist.length) artist = infoTag(info, @"artist");
            if (!album.length) album = infoTag(info, @"album");
            if (!albumArtist.length) albumArtist = infoTag(info, @"album artist") ?: infoTag(info, @"albumartist") ?: infoTag(info, @"album_artist");
            if (!genre.length) genre = infoTag(info, @"genre"); // also the numbered genres of iTunes
            if (!composer.length) composer = infoTag(info, @"composer");
            if (!year) year = yearOf(info[@"year"]) ?: yearOf(info[@"recorded date"]);
        }
        bool complete = true;
        if (inputDemuxer(filename) && ![asset.availableMetadataFormats containsObject:@"org.xiph.vorbis-comment"]) {
            NSDictionary *probe = probeCodec(filename, NULL);
            NSDictionary *info = codecTags(probe);
            complete = probe != nil;
            if (!title.length) title = info[@"title"];
            if (!artist.length) artist = info[@"artist"];
            if (!album.length) album = info[@"album"];
            if (!albumArtist.length) albumArtist = info[@"album_artist"];
            if (!genre.length) genre = info[@"genre"];
            if (!composer.length) composer = info[@"composer"];
            if (!track) track = leadingNumber(info[@"track"]);
            if (!disc) disc = leadingNumber(info[@"disc"]);
            if (!year) year = yearOf(info[@"date"]);
            if (isYes(info[@"compilation"])) compilation = true;
        }
        if (!complete) return 2;
        receive(shortTag(title).UTF8String ?: "", shortTag(artist).UTF8String ?: "", shortTag(album).UTF8String ?: "",
                shortTag(albumArtist).UTF8String ?: "", shortText(genre, 100).UTF8String ?: "", shortTag(composer).UTF8String ?: "",
                track, disc, year, compilation);
        return 0;
    }
}

// The words a file carries: an ID3 USLT frame, the iTunes lyrics tag, or a Vorbis comment. The synchronized frames of ID3
// (SYLT) are not read. Saanru copies the UTF-8 view inside this synchronous callback, which gets "" when there are none.
int64_t afterglow_lyrics(const char *path, void (*receive)(const char *)) {
    @autoreleasepool {
        struct stat st;
        if (stat(path, &st) || !S_ISREG(st.st_mode)) { receive(""); return 1; }
        NSURL *file = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path]];
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:file options:@{AVURLAssetReferenceRestrictionsKey: @(AVAssetReferenceRestrictionForbidAll)}];
        NSString *words = nil;
        for (AVMetadataItem *item in asset.metadata) {
            NSString *name = item.identifier.lowercaseString ?: @"";
            if (![name isEqualToString:@"id3/uslt"] && ![name isEqualToString:@"id3/ult"] && ![name isEqualToString:@"itsk/%a9lyr"] &&
                ![name isEqualToString:@"vorb/lyrics"] && ![name isEqualToString:@"vorb/unsyncedlyrics"]) continue;
            NSString *text = item.stringValue;
            if (text.length) { words = shortText(text, 20000); break; } // a song is some thousands of letters
        }
        receive(words.UTF8String ?: "");
        return 0;
    }
}

// Opens the Sound pane of System Settings. AirPlay receivers, as a HomePod or an Apple TV, are chosen there or in Control
// Center: macOS lets only the system route to them, and every program follows.
void afterglow_open_sound_settings(void) {
    @autoreleasepool {
        NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.Sound-Settings.extension"];
        if (url) [NSWorkspace.sharedWorkspace openURL:url];
    }
}

// The modification time in nanoseconds and the size of a file. False when there is none.
bool afterglow_file_stamp(const char *path, int64_t stamp[2]) {
    struct stat st;
    if (stat(path, &st) || !S_ISREG(st.st_mode)) return false;
    stamp[0] = (int64_t)st.st_mtimespec.tv_sec * 1000000000 + st.st_mtimespec.tv_nsec;
    stamp[1] = st.st_size;
    return true;
}

// The text of a playlist file as UTF-8, or why it cannot be read. Without a byte order mark, what is not UTF-8 is the
// Windows variant of Latin-1, which older players write.
void afterglow_playlist_text(const char *path, int64_t limit, void (*receive)(const char *text, const char *error)) {
    @autoreleasepool {
        int descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
        struct stat st;
        if (descriptor < 0 || fstat(descriptor, &st) || !S_ISREG(st.st_mode)) {
            if (descriptor >= 0) close(descriptor);
            receive("", "This playlist file cannot be opened.");
            return;
        }
        NSFileHandle *file = [[[NSFileHandle alloc] initWithFileDescriptor:descriptor closeOnDealloc:YES] autorelease];
        NSData *data = st.st_size > limit ? nil : [file readDataUpToLength:(NSUInteger)limit + 1 error:NULL];
        if (st.st_size > limit || (int64_t)data.length > limit) { receive("", "This playlist file is too large."); return; }
        if (!data) { receive("", "This playlist file cannot be read."); return; }
        const uint8_t *bytes = data.bytes;
        NSString *text = nil;
        if (data.length >= 2 && ((bytes[0] == 0xFF && bytes[1] == 0xFE) || (bytes[0] == 0xFE && bytes[1] == 0xFF)))
            text = [[NSString alloc] initWithData:data encoding:NSUTF16StringEncoding];
        else {
            if (data.length >= 3 && !memcmp(bytes, "\xEF\xBB\xBF", 3)) data = [data subdataWithRange:NSMakeRange(3, data.length - 3)];
            for (NSNumber *encoding in @[@(NSUTF8StringEncoding), @(NSWindowsCP1252StringEncoding), @(NSISOLatin1StringEncoding)]) {
                text = [[NSString alloc] initWithData:data encoding:encoding.unsignedIntegerValue];
                if (text) break;
            }
        }
        [text autorelease];
        if (!text || [text rangeOfString:@"\0"].location != NSNotFound) { receive("", "This is not a playlist file."); return; }
        receive(text.UTF8String, "");
    }
}

// Decoding for playback. Only the track that is heard and the one after it are wanted; a decoder
// whose ticket is neither stops and removes what it wrote.
static _Atomic int64_t wantedNow, wantedNext;

void afterglow_decode_keep(int64_t now, int64_t next) {
    atomic_store(&wantedNow, now);
    atomic_store(&wantedNext, next);
}

// Blocks, so it is called on a thread. `receive` gets the decoded file, or why there is none.
void afterglow_decode(const char *path, int64_t ticket, void (*receive)(const char *, const char *)) {
    @autoreleasepool {
        BOOL (^dropped)(void) = ^BOOL{ return atomic_load(&wantedNow) != ticket && atomic_load(&wantedNext) != ticket; };
        NSError *error = nil;
        NSString *scratch = codecScratch();
        NSString *file = scratch ? decodedFile([NSString stringWithUTF8String:path], scratch, 0, dropped, &error) : nil;
        if (!file) removeCodecScratch(scratch);
        receive(file.UTF8String ?: "", file ? "" : (error.localizedDescription ?: @"This audio file could not be decoded.").UTF8String);
    }
}

static atomic_bool programEnds;
void afterglow_decode_stop(void) { atomic_store(&programEnds, true); }

void afterglow_decode_start(const char *path, void (*receive)(const char *, const char *)) {
    @autoreleasepool {
        NSError *error = nil;
        NSString *scratch = codecScratch();
        NSString *file = scratch ? decodedFile([NSString stringWithUTF8String:path], scratch, 150, ^BOOL{ return atomic_load(&programEnds); }, &error) : nil;
        if (!file) removeCodecScratch(scratch);
        receive(file.UTF8String ?: "", file ? "" : (error.localizedDescription ?: @"This audio file could not be decoded.").UTF8String);
    }
}

// Apple's decoders stop the whole program at some damaged files. So a song is measured by another process of Afterglow,
// and only that one ends. `receive` gets what it wrote; "damaged" if it ended badly; or "" if it did not run.
void afterglow_measure(const char *path, void (*receive)(const char *)) {
    @autoreleasepool {
        NSPipe *pipe = [NSPipe pipe];
        NSTask *task = [[[NSTask alloc] init] autorelease];
        task.executableURL = NSBundle.mainBundle.executableURL;
        task.arguments = @[@"--measure", [NSString stringWithUTF8String:path]];
        task.standardInput = NSFileHandle.fileHandleWithNullDevice;
        task.standardOutput = pipe;
        task.standardError = NSFileHandle.fileHandleWithNullDevice;
        task.qualityOfService = NSQualityOfServiceUtility;
        if (![task launchAndReturnError:NULL]) { receive(""); return; }
        [pipe.fileHandleForWriting closeFile];
        NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 60;
        while (task.running) {
            bool ends = atomic_load(&programEnds);
            if (ends || NSProcessInfo.processInfo.systemUptime >= deadline) {
                kill(task.processIdentifier, SIGKILL);
                [task waitUntilExit];
                receive(ends ? "" : "damaged");
                return;
            }
            usleep(10000);
        }
        if (task.terminationReason != NSTaskTerminationReasonExit || task.terminationStatus != 0) { receive("damaged"); return; }
        NSData *text = [pipe.fileHandleForReading readDataToEndOfFile];
        NSString *line = [[[NSString alloc] initWithData:text encoding:NSUTF8StringEncoding] autorelease];
        receive([line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].UTF8String ?: "");
    }
}

static void endQuietly(int sign) { _exit(3); }
static void endQuietlyAfter(NSException *exception) { _exit(3); }
// For that process: the system shall not tell the user that Afterglow has quit.
void afterglow_end_quietly(void) {
    NSSetUncaughtExceptionHandler(endQuietlyAfter);
    int signs[] = { SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTRAP };
    for (size_t i = 0; i < sizeof signs / sizeof *signs; i++) signal(signs[i], endQuietly);
}

// Only takes a file that `afterglow_decode` made.
void afterglow_decode_remove(const char *file) {
    @autoreleasepool {
        NSString *directory = [[NSString stringWithUTF8String:file] stringByDeletingLastPathComponent];
        bool ours;
        @synchronized (codecDirectories) { ours = [codecDirectories containsObject:directory]; }
        if (ours) removeCodecScratch(directory);
    }
}

#import "import_picker.inc"

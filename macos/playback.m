#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioFile.h>
#import <ImageIO/ImageIO.h>
#include <CommonCrypto/CommonDigest.h>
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

// Krait copies the four UTF-8 views inside this synchronous callback.
void afterglow_audio_tags(const char *path, void (*receive)(const char *, const char *, const char *, const char *)) {
    @autoreleasepool {
        NSString *filename = [NSString stringWithUTF8String:path];
        NSURL *file = [NSURL fileURLWithPath:filename];
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:file options:@{AVURLAssetReferenceRestrictionsKey: @(AVAssetReferenceRestrictionForbidAll)}];
        NSArray<AVMetadataItem *> *common = asset.commonMetadata;
        NSString *title = tagValue(common, AVMetadataCommonIdentifierTitle);
        NSString *artist = tagValue(common, AVMetadataCommonIdentifierArtist);
        NSString *album = tagValue(common, AVMetadataCommonIdentifierAlbumName);
        NSArray<AVMetadataItem *> *all = asset.metadata;
        NSString *albumArtist = tagValue(all, AVMetadataIdentifieriTunesMetadataAlbumArtist);
        if (!albumArtist.length) albumArtist = tagValue(all, AVMetadataIdentifierID3MetadataBand);
        // Core Audio normalizes Vorbis artist and album, but omits album artist.
        if (!albumArtist.length && [asset.availableMetadataFormats containsObject:@"org.xiph.vorbis-comment"]) {
            NSArray *comments = [asset metadataForFormat:@"org.xiph.vorbis-comment"];
            albumArtist = tagValue(comments, @"vorb/ALBUMARTIST");
            if (!albumArtist.length) albumArtist = tagValue(comments, @"vorb/ALBUM_ARTIST");
        }
        NSString *ext = filename.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"wav"] || [ext isEqualToString:@"wave"]) {
            NSDictionary *info = waveTags(file);
            if (!title.length) title = info[@"title"];
            if (!artist.length) artist = info[@"artist"];
            if (!album.length) album = info[@"album"];
        }
        if (!title.length || !artist.length || !album.length || !albumArtist.length) {
            NSDictionary *info = audioFileProperty(file, kAudioFilePropertyInfoDictionary);
            if (!title.length) title = infoTag(info, @"title");
            if (!artist.length) artist = infoTag(info, @"artist");
            if (!album.length) album = infoTag(info, @"album");
            if (!albumArtist.length) albumArtist = infoTag(info, @"album artist") ?: infoTag(info, @"albumartist") ?: infoTag(info, @"album_artist");
        }
        if (inputDemuxer(filename) && (!title.length || !artist.length || !album.length || !albumArtist.length)) {
            NSDictionary *info = codecTags(probeCodec(filename, NULL));
            if (!title.length) title = info[@"title"];
            if (!artist.length) artist = info[@"artist"];
            if (!album.length) album = info[@"album"];
            if (!albumArtist.length) albumArtist = info[@"album_artist"];
        }
        receive(title.UTF8String ?: "", artist.UTF8String ?: "", album.UTF8String ?: "", albumArtist.UTF8String ?: "");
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
        NSString *file = scratch ? decodedFile([NSString stringWithUTF8String:path], scratch, dropped, &error) : nil;
        if (!file) removeCodecScratch(scratch);
        receive(file.UTF8String ?: "", file ? "" : (error.localizedDescription ?: @"This audio file could not be decoded.").UTF8String);
    }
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

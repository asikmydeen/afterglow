#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioFile.h>
#import <ImageIO/ImageIO.h>
#include <CommonCrypto/CommonDigest.h>
#include <complex.h>
#include <fcntl.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <pthread.h>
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

typedef struct { int64_t track, disc; bool complete; } TrackNumbers;

// Zero stands for a number that the file does not say. `complete` is false when the format needs ffprobe and it gave nothing.
static TrackNumbers trackNumbers(AVURLAsset *asset, NSURL *file, NSString *filename) {
    static NSDictionary *fields;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fields = [@{@"itsk/trkn": @1, @"id3/trck": @1, @"id3/trk": @1, @"vorb/tracknumber": @1,
                    @"itsk/disk": @2, @"id3/tpos": @2, @"id3/tpa": @2, @"vorb/discnumber": @2} copy];
    });
    TrackNumbers found = { 0, 0, true };
    for (AVMetadataItem *item in asset.metadata) {
        int field = [fields[item.identifier.lowercaseString ?: @""] intValue];
        if (field == 1 && !found.track) found.track = itemNumber(item);
        if (field == 2 && !found.disc) found.disc = itemNumber(item);
    }
    if (!found.track && isWave(filename)) found.track = leadingNumber(waveTags(file)[@"track"]);
    if (!found.track && !found.disc && inputDemuxer(filename) &&
        ![asset.availableMetadataFormats containsObject:@"org.xiph.vorbis-comment"]) {
        NSDictionary *probe = probeCodec(filename, NULL);
        NSDictionary *info = codecTags(probe);
        found = (TrackNumbers){ leadingNumber(info[@"track"]), leadingNumber(info[@"disc"]), probe != nil };
    }
    return found;
}

// 0 fills in the track and disc numbers. 1 means that the file cannot be opened, 2 that its format needs FFmpeg and could not be read.
int64_t afterglow_audio_numbers(const char *path, int64_t numbers[2]) {
    @autoreleasepool {
        struct stat st;
        if (stat(path, &st) || !S_ISREG(st.st_mode)) return 1;
        int descriptor = open(path, O_RDONLY | O_CLOEXEC);
        if (descriptor < 0) return 1;
        close(descriptor);
        NSString *filename = [NSString stringWithUTF8String:path];
        NSURL *file = [NSURL fileURLWithPath:filename];
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:file options:@{AVURLAssetReferenceRestrictionsKey: @(AVAssetReferenceRestrictionForbidAll)}];
        TrackNumbers found = trackNumbers(asset, file, filename);
        numbers[0] = found.track;
        numbers[1] = found.disc;
        return found.complete ? 0 : 2;
    }
}

// Krait copies the four UTF-8 views inside this synchronous callback.
void afterglow_audio_tags(const char *path, void (*receive)(const char *, const char *, const char *, const char *, int64_t, int64_t)) {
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
        if (isWave(filename)) {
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
        TrackNumbers numbers = trackNumbers(asset, file, filename);
        receive(title.UTF8String ?: "", artist.UTF8String ?: "", album.UTF8String ?: "", albumArtist.UTF8String ?: "",
                numbers.track, numbers.disc);
    }
}

// AVAudioPlayer belongs to one serial queue. Window calls only change the requested state
// and read its snapshot. No lock is held while opening, preparing, starting, seeking or stopping audio.
static dispatch_queue_t audioQueue(void) {
    static dispatch_once_t once;
    static dispatch_queue_t queue;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("app.afterglow.audio", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static int64_t generation, status, duration, position, seekVersion;
static bool playing;
static int64_t volume = 75;
static NSString *selected;
static NSString *spectrumSource; // Read or replaced under lock; the queued spectrum block retains its own path.
static char reason[1024];

enum { bands = 12, fftSize = 2048 };
static dispatch_queue_t spectrumQueue(void) {
    static dispatch_once_t once;
    static dispatch_queue_t queue;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("app.afterglow.spectrum", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

// Only spectrumQueue uses the decoder, PCM buffer and FFT tables.
static AVAudioFile *decoder;
static AVAudioPCMBuffer *pcm;
static int64_t decoderID;
static float taper[fftSize];
static float complex roots[fftSize / 2];
static int reverseBits[fftSize];

static void closeDecoder(void) {
    [pcm release]; pcm = nil;
    [decoder release]; decoder = nil;
    decoderID = 0;
}

static void analyzeChannel(const float *samples, int count, double rate, double energy[bands]) {
    static const int edges[bands + 1] = { 25, 60, 110, 180, 300, 500, 830, 1400, 2400, 4000, 6700, 11000, 20000 };
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (int i = 0; i < fftSize; i++) {
            double angle = 2 * M_PI * i / fftSize;
            taper[i] = (1 - cos(angle)) * 0.5;
            if (i < fftSize / 2) roots[i] = cos(angle) - I * sin(angle);
            reverseBits[i] = (reverseBits[i / 2] >> 1) + (i % 2) * (fftSize / 2);
        }
    });

    float complex values[fftSize] = {0};
    for (int i = 0; i < count; i++) values[reverseBits[i]] = samples[i] * taper[i];
    for (int half = 1; half < fftSize; half *= 2) {
        int width = half * 2, stride = fftSize / width;
        for (int first = 0; first < fftSize; first += width) {
            for (int j = 0; j < half; j++) {
                int a = first + j, b = a + half;
                float complex even = values[a], odd = values[b] * roots[j * stride];
                values[a] = even + odd;
                values[b] = even - odd;
            }
        }
    }
    int band = 0;
    for (int i = 1; i < fftSize / 2; i++) {
        double hz = i * rate / fftSize;
        while (band < bands && hz >= edges[band + 1]) band++;
        if (band == bands) break;
        if (hz < edges[0]) continue;
        double re = crealf(values[i]), im = cimagf(values[i]);
        energy[band] += re * re + im * im;
    }
}

static void readSpectrum(NSString *path, int64_t id, int64_t ms, int64_t result[bands]) {
    if (decoderID != id) {
        closeDecoder();
        decoderID = id;
        decoder = [[AVAudioFile alloc] initForReading:[NSURL fileURLWithPath:path]
                commonFormat:AVAudioPCMFormatFloat32 interleaved:NO error:NULL];
        AVAudioFormat *format = decoder.processingFormat;
        if (format.channelCount > 0 && format.channelCount <= 32 && isfinite(format.sampleRate) && format.sampleRate > 0) {
            pcm = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:fftSize];
        }
    }
    if (!pcm) return;
    double rate = pcm.format.sampleRate;
    // Use the audio ending at the playhead. A future note must not appear during silence.
    AVAudioFramePosition end = (AVAudioFramePosition)(ms * rate / 1000);
    AVAudioFrameCount wanted = (AVAudioFrameCount)MIN(end, fftSize);
    if (!wanted) return;
    decoder.framePosition = end - wanted;
    if (![decoder readIntoBuffer:pcm frameCount:wanted error:NULL] || !pcm.frameLength || !pcm.floatChannelData) return;

    double energy[bands] = {0};
    unsigned channels = pcm.format.channelCount;
    for (unsigned c = 0; c < channels; c++) analyzeChannel(pcm.floatChannelData[c], pcm.frameLength, rate, energy);
    // Positive-frequency FFT energy, corrected for the Hann window's mean square (3/8).
    double scale = 2.0 / (fftSize * fftSize * 0.375 * channels);
    for (int b = 0; b < bands; b++) {
        double power = energy[b] * scale;
        if (isfinite(power) && power > 1e-6) result[b] = MIN(100, lround((10 * log10(power) + 60) * (100.0 / 60)));
    }
}

// A UI poll copies one snapshot. At most one read can be queued or running, and closed
// visualizers do no analysis. Track and seek versions prevent old PCM from resurfacing.
static bool spectrumBusy;
static int64_t spectrumID, spectrumSeek, spectrumPosition, latestSpectrum[bands];

void afterglow_audio_spectrum(int64_t result[bands]) {
    memset(result, 0, sizeof latestSpectrum);
    pthread_mutex_lock(&lock);
    if (playing) {
        int64_t id = generation, revision = seekVersion, ms = position;
        bool matches = id == spectrumID && revision == spectrumSeek;
        int64_t age = ms - spectrumPosition;
        if (matches && age >= 0 && age <= 200) memcpy(result, latestSpectrum, sizeof latestSpectrum);
        if (!spectrumBusy && (!matches || age < 0 || age >= 50)) {
            spectrumBusy = true;
            NSString *path = spectrumSource;
            dispatch_async(spectrumQueue(), ^{
                @autoreleasepool {
                    int64_t values[bands] = {0};
                    pthread_mutex_lock(&lock);
                    bool valid = playing && id == generation && revision == seekVersion;
                    pthread_mutex_unlock(&lock);
                    if (valid) readSpectrum(path, id, ms, values);
                    pthread_mutex_lock(&lock);
                    if (playing && id == generation && revision == seekVersion) {
                        spectrumID = id;
                        spectrumSeek = revision;
                        spectrumPosition = ms;
                        memcpy(latestSpectrum, values, sizeof latestSpectrum);
                    }
                    spectrumBusy = false;
                    pthread_mutex_unlock(&lock);
                }
            });
        }
    }
    pthread_mutex_unlock(&lock);
}

// Only the queue accesses these two values.
static AVAudioPlayer *player;
static NSString *playerOriginal;
static NSString *playerScratch;
static int64_t appliedSeek;

static bool current(int64_t id) {
    pthread_mutex_lock(&lock);
    bool active = id == generation;
    pthread_mutex_unlock(&lock);
    return active;
}

static void closePlayer(void) {
    [player stop];
    [player release];
    player = nil;
    [playerOriginal release]; playerOriginal = nil;
    removeCodecScratch(playerScratch);
    [playerScratch release]; playerScratch = nil;
}

static void reportError(int64_t id, NSString *message) {
    pthread_mutex_lock(&lock);
    if (generation == id) {
        fail(reason, sizeof reason, message);
        status = -1;
        playing = false;
    }
    pthread_mutex_unlock(&lock);
}

// Sample only the playing request. An older sample must never replace a newly requested seek.
static void sampleLater(int64_t id) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_MSEC), audioQueue(), ^{
        @autoreleasepool {
            if (!current(id)) return;
            bool running = player.isPlaying;
            int64_t ms = milliseconds(player.currentTime);
            pthread_mutex_lock(&lock);
            if (id == generation && appliedSeek == seekVersion && playing) {
                position = running ? ms : duration;
                playing = running;
            }
            bool again = id == generation && playing;
            pthread_mutex_unlock(&lock);
            if (again) sampleLater(id);
        }
    });
}

// The serial queue alone touches hardware gain. A cancellation during a slow setter silences
// the old player before the queue can start its successor.
static void applyVolume(int64_t id) {
    pthread_mutex_lock(&lock);
    bool active = id == generation && playing;
    int64_t requested = volume;
    pthread_mutex_unlock(&lock);
    if (!active) return;

    player.volume = (float)requested / 100;
    pthread_mutex_lock(&lock);
    active = id == generation && playing;
    pthread_mutex_unlock(&lock);
    if (!active) player.volume = 0;
    // A newer volume request has its own queued callback, which reads the latest gain.
}

static void beginPlayback(int64_t id, NSString *path, bool resume) {
    @autoreleasepool {
        if (!current(id)) return;
        if (!resume || ![playerOriginal isEqualToString:path]) {
            closePlayer();
            NSError *error = nil;
            player = openFile(path, &error);
            BOOL prepared = player && isfinite(player.duration) && player.duration > 0 && [player prepareToPlay];
            if (!prepared && inputDemuxer(path)) {
                [player release]; player = nil;
                playerScratch = [codecScratch() copy];
                NSString *decoded = decodedFile(path, playerScratch, ^BOOL{ return !current(id); }, &error);
                if (decoded && current(id)) player = openFile(decoded, &error);
                prepared = player && isfinite(player.duration) && player.duration > 0 && [player prepareToPlay];
            }
            if (!prepared) {
                closePlayer();
                reportError(id, error.localizedDescription ?: @"This audio file could not be prepared for playback.");
                return;
            }
            playerOriginal = [path copy];
        } else {
            [player stop];
            if (![player prepareToPlay]) { reportError(id, @"The audio file could not resume."); return; }
        }
        int64_t ms = milliseconds(player.duration);
        pthread_mutex_lock(&lock);
        bool active = id == generation;
        int64_t from = MIN(position, ms);
        appliedSeek = seekVersion;
        pthread_mutex_unlock(&lock);
        if (!active) return;

        // A canceled start can finish inside AVFoundation. Keep it silent until the generation
        // is checked again after play returns.
        player.volume = 0;
        player.currentTime = from / 1000.0;
        if (![player play]) { reportError(id, @"The audio output could not start playback."); return; }

        pthread_mutex_lock(&lock);
        active = generation == id;
        if (active) {
            duration = status = ms;
            [spectrumSource release]; spectrumSource = [player.url.path copy];
            playing = true;
            if (appliedSeek == seekVersion) position = from;
        }
        pthread_mutex_unlock(&lock);
        if (active) {
            applyVolume(id);
            sampleLater(id);
        } else {
            [player pause];
        }
    }
}

static int64_t request(NSString *path, int64_t percent, bool resume) {
    pthread_mutex_lock(&lock);
    int64_t id = ++generation;
    if (!resume) {
        dispatch_async(spectrumQueue(), ^{ closeDecoder(); });
        [selected release];
        selected = [path copy];
        volume = MAX(0, MIN(100, percent));
        duration = position = 0;
        seekVersion++;
    } else if (duration > 0 && position >= duration) {
        position = 0;
        seekVersion++;
    }
    playing = false;
    status = 0;
    NSString *file = selected;
    // The copied block retains the path until the native queue has finished with it.
    dispatch_async(audioQueue(), ^{ beginPlayback(id, file, resume); });
    pthread_mutex_unlock(&lock);
    return id;
}

int64_t afterglow_audio_start(const char *path, int64_t percent) {
    @autoreleasepool { return request([NSString stringWithUTF8String:path], percent, false); }
}

int64_t afterglow_audio_resume(void) { return request(nil, 0, true); }

int64_t afterglow_audio_ready(int64_t id, char *error, int64_t capacity) {
    pthread_mutex_lock(&lock);
    bool stale = id <= 0 || id != generation;
    int64_t value = stale ? -1 : status;
    if (value < 0 && capacity > 0) snprintf(error, (size_t)capacity, "%s", stale ? "Playback request superseded." : reason);
    pthread_mutex_unlock(&lock);
    return value;
}

static void cancel(bool unload) {
    pthread_mutex_lock(&lock);
    generation++;
    playing = false;
    status = 0;
    if (unload) {
        dispatch_async(spectrumQueue(), ^{ closeDecoder(); });
        [selected release];
        selected = nil;
        [spectrumSource release]; spectrumSource = nil;
        duration = position = 0;
    }
    dispatch_async(audioQueue(), ^{
        @autoreleasepool { if (unload) closePlayer(); else [player pause]; }
    });
    pthread_mutex_unlock(&lock);
}

void afterglow_audio_pause(void) { cancel(false); }
void afterglow_audio_unload(void) { cancel(true); }

void afterglow_audio_seek(int64_t ms) {
    pthread_mutex_lock(&lock);
    if (!selected) { pthread_mutex_unlock(&lock); return; }
    int64_t id = generation, version = ++seekVersion;
    position = MAX(0, ms);
    if (duration > 0) position = MIN(position, duration);
    if (duration > 0 && position == duration) playing = false;
    int64_t target = position;
    dispatch_async(audioQueue(), ^{
        @autoreleasepool {
            pthread_mutex_lock(&lock);
            bool active = id == generation && version == seekVersion;
            pthread_mutex_unlock(&lock);
            if (!active || !player) return;
            bool end = target >= milliseconds(player.duration);
            if (end) [player pause];
            player.currentTime = end ? player.duration : target / 1000.0;
            appliedSeek = version;
            pthread_mutex_lock(&lock);
            if (end && id == generation && version == seekVersion) { position = duration; playing = false; }
            pthread_mutex_unlock(&lock);
        }
    });
    pthread_mutex_unlock(&lock);
}

void afterglow_audio_volume(int64_t percent) {
    pthread_mutex_lock(&lock);
    volume = MAX(0, MIN(100, percent));
    int64_t id = generation;
    dispatch_async(audioQueue(), ^{
        @autoreleasepool { applyVolume(id); }
    });
    pthread_mutex_unlock(&lock);
}

int64_t afterglow_audio_position(void) {
    pthread_mutex_lock(&lock); int64_t ms = position; pthread_mutex_unlock(&lock);
    return ms;
}

bool afterglow_audio_playing(void) {
    pthread_mutex_lock(&lock); bool active = playing; pthread_mutex_unlock(&lock);
    return active;
}

#import "import_picker.inc"

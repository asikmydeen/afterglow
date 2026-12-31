# Codec fixtures

All ten recordings encode the same original one-second, 550 Hz sine wave. The source was mono, signed 16-bit PCM at 22,050 Hz with a peak amplitude of 12,000. No third-party recording is included.

FFmpeg 9.0.2 encoded the MP3, AAC, ALAC, FLAC, Vorbis, Opus, WMA and WavPack fixtures. The Monkey’s Audio 13.74 SDK console encoder produced `extended/10.ape` at its normal compression setting. The FLAC contains the project’s `tests/audio/oriented.jpg` as its front cover. Raw ADTS has no embedded tags. The other recordings have a title identifying their codec, the artist “Afterglow test” and the album “Format studies”.

The Krait test imports these folders through the library’s HTTP API using a temporary SQLite database and private artwork directory. It opens each imported path at zero volume and waits for the native playhead to advance. The extended-format checks run when FFmpeg and ffprobe are installed.

`numbered/` holds shorter tones tagged as track 7 of 12 on disc 2 of 3, one for each way a container writes these numbers. FFmpeg encoded all but `apev2.ape`, which is `extended/10.ape` with a new APEv2 tag. RIFF INFO in `info.wav` has no field for a disc.

`described/` holds shorter tones with the genre Jazz, the date 2003-05-01, a guest in the artist credit and a compilation flag. FFmpeg encoded them. In `id3.mp3` the tag is written by hand, with a real `TCMP` frame and the numbered genre `(8)`; `predefined.m4a` has the numbered genre atom `gnre`; `apev2.ape` is `extended/10.ape` with a new APEv2 tag. RIFF INFO in `info.wav` has no field for a compilation.

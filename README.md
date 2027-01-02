# Afterglow

Afterglow is a local macOS music player built with Saanru 0.7.1. Your library starts empty. Choose **Import** to add your music, then select a track and press Play. You can browse another collection while the current track plays.

[Build the application](#build-and-test) · [Turntable](docs/player.jpg) · [Spectrum](docs/spectrum.jpg)

## Your library

Choose **Import** (⌘O), then select files, folders, or a mix of both. You can also drop them on the window, or open a recording with Afterglow from Finder to import and play it. Afterglow searches every selected folder and its subfolders for music. It skips hidden entries, symlinks encountered inside folders, and unreadable recordings. While it reads the recordings, the status line says how many have come, how fast, and how long the rest takes; the import summary shows how many recordings were added, already in the library, or skipped. Afterglow references the original files, so leave them in place. Re-importing a folder picks up new recordings without duplicating existing ones.

MP3, AAC, M4A (AAC or Apple Lossless), M4B, audio MP4, WAV, AIFF, FLAC, CAF, Ogg Vorbis and Opus are supported. Afterglow uses the Mac’s native decoder where available. For WMA, WavPack, Monkey’s Audio (APE), and Ogg files the native decoder cannot play, it can use a local installation of FFmpeg with ffprobe. Homebrew’s `ffmpeg` package supplies both. These formats are decoded to temporary audio for playback.

Browse by **Albums**, **Artists**, **Songs** or **Playlists**. Albums play in the order of their disc and track numbers. Libraries from earlier versions have these numbers read in the background after an upgrade.

Right-click a track or an album to remove it from the library. The files stay on your disk.

Album and album-artist tags determine how tracks are grouped. Untagged tracks use their containing folder as the album. Two untagged folders with the same name stay separate.

Embedded album art appears on the shelf and the turntable sleeve. For a folder containing one album, Afterglow also looks for a cover, front, or folder image beside its tracks. The image button beside the album picker lets you choose a different cover. Afterglow saves a local thumbnail and keeps a manual choice when you re-import the music.

Choose **Playlists** or **New playlist** (⌘N). The **+** on a track adds it to a new or existing playlist. The pencil renames the selected playlist. The trash button deletes it after confirmation. The **−** on a playlist track removes just that membership. Playlists take their cover from their first track.

**Search** answers while you type, by song, artist, album or genre. It ignores case and accents and forgives typing mistakes.

Or say what you want to hear: “calm music for reading”, “90s rock, no metal”, “something like Bon Iver”. Afterglow picks songs that fit from your whole library. Years, artists and exclusions are taken literally. On macOS 26 with Apple Intelligence, Apple’s on-device model judges the mood and the genres. It reads only your request and the names of your genres, and nothing leaves your Mac. **Save** keeps the result as a playlist.

**Mixes** has ready ones, such as Calm, Energetic, The 90s and Most Played. To know how your songs sound, Afterglow listens to them once in the background after an import, and the status line says how far it is and how long the rest takes.

## Playing music

**Turntable** (⌘1) shows the active album sleeve and spinning record in perspective. **Spectrum** (⌘2) displays twelve frequency bands measured from the current recording, over the whole stage. The levels follow the playhead even with the output muted. The system’s Reduce Motion preference makes the visualizer static. **Lyrics** (⌘3) shows the words of the song beside the title, as one list with the line being sung in the middle. The words come from a `.lrc` file beside the recording, from the file itself, or from [LRCLIB](https://lrclib.net), which is asked once per song and keeps no record. Scroll through the list to read ahead; it follows the music again as soon as the line being sung is back in sight, or at once with **Back to now**. When the words are not those being sung, **Look for Other Lyrics** in the Playback menu takes the next match that fits the length. Words with times follow the playhead; others are shown to read at your own pace. **Look Up Lyrics Online** in the Playback menu turns the network off, and Afterglow remembers that.

When more than one device can play, a menu at the lower right names the one that does and sends the sound to another, as AirPods once they are connected. The track goes on where it was, the choice is remembered, and a device that goes away gives the sound back to the one of the system. AirPlay receivers, as a HomePod or an Apple TV, are chosen by the system: **AirPlay or Another Output…** in the Playback menu opens its Sound settings, and Afterglow follows.

Tracks follow each other without a gap. Drag the position slider to seek, or use the ±10 s buttons. A recording that cannot be played is named above the player and left out.

Use **Space** or **⌘P** to play or pause, **⌘←** and **⌘→** to skip, **⌘↑** and **⌘↓** for the volume, and **⌘⇧M** to mute. Media keys, headphone buttons and Now Playing in Control Center work too.

Right-click a track for **Play Next** and **Add to Queue**. Open **Queue** (⌘U) to see the order, move tracks, or remove them. A track is in the queue once, so adding it again moves it. **Shuffle** shuffles upcoming tracks, preserving the current song and its history. **Repeat** cycles through off, all tracks and one track.

Afterglow remembers the queue, the place in the track, the volume and the repeat mode. It starts paused.

Library metadata and playlist membership live in `~/Library/Application Support/Afterglow/Library.sqlite3`. Cached covers live in the adjacent `Artwork` folder, and `settings.json` beside it holds the queue and playback settings. On upgrade, Afterglow removes the original built-in recordings and untouched factory collections. Imported files, chosen covers and edited playlists are preserved. To open another database, run the bundle executable with `--db PATH`. The queue is not remembered then.

## Build and test

Use macOS 14 or later, Saanru 0.7.1 and the Xcode command line tools. SQLite and the frameworks come with macOS. [saanru.toml](saanru.toml) names the packages, the native sources and what the app bundle contains, so no command needs compiler flags.

```sh
saanru install
saanru check
SAANRU_AUDIO=- saanru test
./build-app.sh
/usr/bin/open dist/Afterglow.app
```

`saanru install` fetches the packages in `packages.lock`. `SAANRU_AUDIO=-` silences the `audio` package. To test one module, add `--filter store::`. The tests of Ogg, Opus, WMA, WavPack and APE only run with FFmpeg and ffprobe installed. `saanru run` starts the app from source.

`build-app.sh` runs `saanru bundle` and prints the path of the app. It signs ad hoc and needs no certificate. `--universal` builds for Apple silicon and Intel. `--sign` and `--notarize` prepare the app for other Macs. [Releasing](docs/releasing.md) explains both and the GitHub workflows.

### Performance profiling

From the project directory, run `python3 tools/profile_window.py --headless` to measure HTTP reads and virtual-list scrolling with 10,000 tracks. Run `./build-app.sh`, then `python3 tools/profile_window.py`, to profile scrolling during muted playback in the native window. Keep that window visible during the measurement. Both commands create a temporary SQLite library and audio fixture. For a quick functional check, use `--smoke`. [Earlier measurements](docs/performance.md)

## How it works

The `std::ui` window talks to its own `std::http` service on a kernel-assigned loopback port. The UI supplies a new bearer token on each launch. The backend accesses SQLite through its C API and uses prepared statements. The service stops when the window closes. Krait’s `audio` package plays, `dsp` measures the spectrum and `media` talks to the system’s media controls. `src/deck.kr` hands the player one track ahead. Search and mixes are the package [`tunemind`](packages/tunemind/README.md), which other programs can use too. A small Objective-C adapter reads tags and artwork, and has FFmpeg decode what macOS cannot.

## Krait regression examples

### A virtual list can pick up an unrelated function’s effects

An earlier 0.3.2 build reported `E_UI` for a pure virtual-list view when an unrelated top-level function named `start` had side effects. Krait commit `39a1605` fixed the name lookup. With the updated installed compiler, this example passes and a row that calls a function that prints still fails with `E_UI`.

```sh
krait check repros/ui_list_start.kr --json
```

### The first native frame can stay on the loading screen

An earlier macOS 0.3.2 build sometimes kept showing “Loading tracks…” after an asynchronous update had delivered two tracks. Krait commit `5ffd86a` fixed frame presentation. With the updated installed compiler, three separate window launches painted the delivered rows without a click or resize.

The example opens a separate native window and logs the incoming update so the on-screen state can be compared with the model. Its header contains the build and run commands. [Startup frame reproduction](repros/native_startup_frame.snru)

### Waiting for a native worker blocks the window thread

Krait's `join` waits for the worker and suspends every task on the calling thread. In Krait 0.4.0, `worker.await` lets other tasks continue. Afterglow uses it while reading imported audio and artwork. The example starts a worker that sleeps for 350 ms and puts a second task on the ready queue. Replace `join(worker)` with `worker.await` to see the peer run before the worker finishes. [Runnable example](repros/join_blocks_scheduler.snru)

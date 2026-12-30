# Afterglow

Afterglow is a local macOS music player built with Krait 0.4.0. Your library starts empty. Import an audio file or an album folder, choose a track, and press Play. You can browse another collection while the current track plays.

[Open the built application](dist/Afterglow.app) · [Turntable](docs/player.jpg) · [Spectrum](docs/spectrum.jpg)

## Your library

**Import audio** opens the native file picker. **Import folder** (⌘⇧O) imports supported files directly inside a folder. Afterglow references the original audio files, so leave them in place. Tagged tracks are grouped by album title and album artist. Untagged individual files go into Imports. Untagged album-folder imports use the folder name. Importing the same path again preserves its existing recording.

Embedded album art appears on the shelf and the turntable sleeve. For a folder containing one album, Afterglow can also pick up a sibling cover image. The image button beside the album picker lets you choose a different cover. Afterglow saves a local thumbnail and keeps a manual choice when you re-import the music.

Choose **Playlists** or **New playlist** (⌘N). The **+** on a track adds it to a new or existing playlist. The pencil renames the selected playlist. The trash button deletes it after confirmation. The **−** on a playlist track removes just that membership. Playlists take their cover from their first track.

Search by song, artist or album name across the active library. Search ignores case and accents and shows the first 100 matches. Clearing the field restores the previous collection.

## Playing music

**Turntable** (⌘1) shows the active album sleeve and spinning record in perspective. **Spectrum** (⌘2) displays twelve frequency bands measured from the current recording. The levels follow the playhead even with the output muted. The system’s Reduce Motion preference makes the visualizer static.

Use **⌘P** to play or pause, **⌘←** and **⌘→** to skip, and **⌘⇧M** to mute. Open **Queue** (⌘U) to see the playback order. **Shuffle** shuffles upcoming tracks, preserving the current song and its history. Before playback starts, it shuffles and plays the current view. **Repeat** cycles through off, all tracks and one track.

The deck shows **Starting…** while AVFoundation prepares the recording on a background queue. You can browse, seek, pause or skip during startup. **Now playing** appears when the audio player confirms playback.

Library metadata and playlist membership live in `~/Library/Application Support/Afterglow/Library.sqlite3`. Cached covers live in the adjacent `Artwork` folder. On upgrade, Afterglow removes the original built-in recordings and untouched factory collections. Imported files, chosen covers and edited playlists are preserved. To open another database, run the bundle executable with `--db PATH`.

## Build and test

Use macOS, Krait 0.4.0 and the Xcode command line tools. SQLite, AVFoundation, ImageIO and CoreGraphics come with macOS. The app reads recordings from the locations you import.

```sh
krait test src/main.kr --cc-flags "macos/playback.m -framework AVFoundation -framework Foundation -framework ImageIO -framework CoreGraphics"
./build-app.sh
/usr/bin/open dist/Afterglow.app
```

The build script invokes `krait build`, packages the executable and icon, and ad-hoc signs the application. To run the source directly, use the same native audio flags.

```sh
krait run src/main.kr --cc-flags "macos/playback.m -framework AVFoundation -framework Foundation -framework ImageIO -framework CoreGraphics"
```

### Performance profiling

From the project directory, run `python3 tools/profile_window.py --headless` to measure HTTP reads and virtual-list scrolling with 10,000 tracks. Run `python3 tools/profile_window.py` to profile scrolling during muted playback in the native window. Keep that window visible during the measurement. Both commands create a temporary SQLite library and audio fixture. For a quick functional check, use `--smoke`. [Earlier measurements](docs/performance.md)

## How it works

The `std::ui` window talks to its own `std::http` service on a kernel-assigned loopback port. The UI supplies a new bearer token on each launch. The backend accesses SQLite through its C API and uses prepared statements. The service stops when the window closes. A small Objective-C adapter connects Krait’s playback controls to AVFoundation.

## Krait regression examples

### A virtual list can pick up an unrelated function’s effects

An earlier 0.3.2 build reported `E_UI` for a pure virtual-list view when an unrelated top-level function named `start` had side effects. Krait commit `39a1605` fixed the name lookup. With the updated installed compiler, this example passes and a row that calls a function that prints still fails with `E_UI`.

```sh
krait check repros/ui_list_start.kr --json
```

### The first native frame can stay on the loading screen

An earlier macOS 0.3.2 build sometimes kept showing “Loading tracks…” after an asynchronous update had delivered two tracks. Krait commit `5ffd86a` fixed frame presentation. With the updated installed compiler, three separate window launches painted the delivered rows without a click or resize.

The example opens a separate native window and logs the incoming update so the on-screen state can be compared with the model. Its header contains the build and run commands. [Startup frame reproduction](repros/native_startup_frame.kr)

### Waiting for a native worker blocks the window thread

Krait's `join` waits for the worker and suspends every task on the calling thread. In Krait 0.4.0, `worker.await` lets other tasks continue. Afterglow uses it while reading imported audio and artwork. The example starts a worker that sleeps for 350 ms and puts a second task on the ready queue. Replace `join(worker)` with `worker.await` to see the peer run before the worker finishes. [Runnable example](repros/join_blocks_scheduler.kr)

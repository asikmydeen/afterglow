# Performance with 10,000 tracks

These are historical measurements from builds that included bundled music and an in-app demo. The current player starts with an empty library.

Measured on an Apple M5 Pro with 48 GiB of memory and macOS 27.3. The packaged application used a fresh in-memory SQLite database for each run. The 10,000 distinct catalog entries reference twelve bundled WAV files. These measurements exercise metadata loading, playback and a virtualized scrolling list. They do not measure importing or decoding 10,000 different audio files.

## Krait 0.4.0 with the 3D spectrum

One real 1100 × 790 window loaded the 10,000-track demo, played muted audio with the 12-band spectrum visible, and received 73 native wheel events. The final viewport showed track 10000 · Still Life. WindowServer reported zero overlap in 53 samples taken roughly 100 ms apart during the workload.

| Rendered frames | Event to draw, median | p99 | Longest frame | GPU, median | Peak resident memory |
|---:|---:|---:|---:|---:|---:|
| 165 | 0.64 ms | 7.04 ms | 8.37 ms | 2.57 ms | 114.28 MiB |

SQLite prepared the demo in 33 ms. Fetching and decoding its catalog took 10 ms. The app used its own in-memory database. These figures come from one completed native run.

The final packaged app also completed its database and headless layout benchmark. Across 21 full 10,000-track reads, the median was 9.00 ms and p95 was 9.86 ms. Across 31 scrolls in each group, the median was 2.89 ms for a one-row scroll and 2.94 ms for a distant jump. The final row was inside the viewport.

[See the spectrum playing while the list shows the final track](spectrum-demo.jpg)

## Play responsiveness on Krait 0.3.2

On the M5 Pro, three fresh native windows per version played the same bundled recording, muted, from an in-memory library. The runs alternated between versions. A temporary wrapper around the real window's update function recorded the time spent handling the first Play command and the time until the model first reported playback.

| Measurement from Play, in milliseconds | Run 1 | Run 2 | Run 3 |
|---|---:|---:|---:|
| Original handler returned | 101.723 | 87.018 | 84.513 |
| Background audio handler returned | 0.031 | 0.015 | 0.030 |
| Background audio playback confirmed in the UI | 96.482 | 80.205 | 98.382 |

The original handler returned when playback was confirmed. With background preparation, the window can handle the next input while the audio device starts. These checks measure software events. Measuring sound at the speaker would require an audio capture.

In a separate run, a test build added a 500 ms wait before AVFoundation prepared the track. The native window handled **New Playlist** 33 ms after Play and received playback confirmation at 606 ms. The packaged app has no artificial delay.

The rebuilt package also completed the 10,000-track scroll script with a capture. That run recorded 363 frames, with 8.32 ms median event-to-draw time, 9.03 ms at p99 and a 9.14 ms maximum. These are single-machine observations.

## Native window before the playback change

Three launches of `python3 tools/profile_window.py` opened the 1016 × 650 window, started muted audio with playback animations and issued 73 scroll events. The third launch also saved a PNG. Krait reports the interval from an event to the frame being drawn, and separately the GPU time. The measurements include opening the window and switching to the demo. The longest-frame statistic does not identify which event caused it.

| Run | Frames | Median event to draw | p99 | Longest | Median GPU | Peak resident memory |
|---|---:|---:|---:|---:|---:|---:|
| 1 | 367 | 7.88 ms | 9.21 ms | 122.03 ms | 1.55 ms | 104.7 MiB |
| 2 | 348 | 7.90 ms | 9.22 ms | 134.24 ms | 1.90 ms | 106.2 MiB |
| 3, with capture | 386 | 7.83 ms | 9.32 ms | 120.17 ms | 1.55 ms | 149.0 MiB |

[See the last track in the native window](load-demo.jpg)

## Database, HTTP and layout

Three launches of `dist/Afterglow.app/Contents/MacOS/Afterglow --benchmark`. Each process created the demo over HTTP, then performed one warm-up and 21 timed reads of all 10,000 tracks. Each read includes the SQLite query, serialization, loopback transfer, and decoding into Krait objects.

| Run | Create demo over HTTP | Median read | p95 read | Longest read |
|---|---:|---:|---:|---:|
| 1 | 59.21 ms | 11.32 ms | 13.03 ms | 13.63 ms |
| 2 | 53.64 ms | 12.88 ms | 16.60 ms | 19.09 ms |
| 3 | 63.78 ms | 12.91 ms | 14.28 ms | 14.74 ms |

Each process also performed 31 one-row scrolls and 31 distant jumps in the 1016 × 720 headless player view, after one warm-up for each operation. The test compared each layout to a freshly constructed view and checked that track 10,000 intersected the final viewport. Across runs, median one-row scroll times ranged from 3.52 to 4.49 ms and median jumps ranged from 4.13 to 4.49 ms.

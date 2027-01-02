# tunemind

Finds and mixes music on this computer. Search with typing mistakes, how songs sound, and requests in plain words such as
"calm 90s jazz, no vocals". Nothing is sent anywhere. It knows nothing of windows or databases, so any program can use it.

```saanru
// fragment
let index = tunemind::Index::new(&songs);                    // tunemind::Song: id, title, artist, album, genre, year, ...
let hits = index.search("clare de lune", 50);                 // while one types
let plan = tunemind::request::understand("calm 90s jazz, no metal", &index);
let ids = tunemind::mix::pick(&index, &plan, 40, seed, clock_ms());
let mixes = tunemind::mix::ready(&index);                     // Calm, Energetic, The 90s, Most played, ...
```

| Part | What it does |
|---|---|
| `Index` | the texts of the library in one piece of memory, folded: no case, no accents. A word can be the start of another; one that is nowhere is taken for similar ones |
| `sound::measure(path)` | loudness, brightness, tempo, beat and bass of three pieces of a file. It computes, so give it to `on_thread`. `encode` and `decode` are for a database |
| `request::understand(text, &index)` | years, artists, genres, exclusions and the history by rules, and the mood by a list of words |
| `ai::open(library)` | Apple's on-device model, from macOS 26 with Apple Intelligence. `ask` sends the request and at most 40 names of genres, and `request::improve` takes mood, genres and title from the answer. Years, artists and exclusions stay as the rules read them, since the model invents years |
| `mix::pick` | songs that fit, from the whole library, at most a few of each artist. Another seed gives other songs |

"Calm" and "fast" are relative to the library: the calmest tenth of it, not a fixed number.

## The model

Apple offers its model to Swift only. `interop/ai.swift` is all of that. `interop/build.sh FOLDER` makes
`libtunemind-ai.dylib` of it, which is loaded when the program runs, so programs build and work without it.

## Speed

`examples/bench.snru`, on an Apple M5 Pro. The model takes about 1.5 s for each request, for any size of the library.

| | 10,000 songs | 100,000 songs |
|---|---|---|
| make the index | 20 ms | 235 ms |
| search | 0.6 to 1.6 ms | 6 to 22 ms |
| pick a mix | 1.1 ms | 10 ms |

The GPU is not used: Saanru's maps for it take whole numbers only, and one search is done before a GPU would have started.

## Not covered

- Texts are folded with Core Foundation, so it is for macOS and iOS.
- The words for moods are English. The model understands more languages.
- How a song feels is only guessed from its sound: a loud ballad counts as energetic.

## Tests

`saanru test tests/tunemind_test.snru`. `examples/ask.snru` asks the model.

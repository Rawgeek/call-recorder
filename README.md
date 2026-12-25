# Call Recorder

A private, local-first call recorder for macOS. Call Recorder records both sides of a call,
transcribes it on your Mac with GigaAM Multilingual v2 or with a speech endpoint you choose, labels who spoke,
and keeps every transcript
searchable by keyword and by meaning. Codex can search, read, and curate the library through a
built-in MCP server.

Audio, transcripts, voice profiles, and the search index stay on the machine. Audio leaves it only
when Remote endpoint is chosen in Settings, Models, Speech reader.

![The menu-bar panel while recording](docs/images/menu-bar-recording.png)

## Features

**Recording**

- Records both sides of a call: the microphone and the system audio.
- Optional automatic start when another app opens the microphone, with automatic stop a couple
  of seconds after the call ends.
- Automatic recording stays inside limits: an app that is not a call never starts one, a
  recording shorter than the floor is set aside, and one that reaches the ceiling is stopped.
  Recording you start and stop by hand is kept whatever it holds.
- A meeting that ends can leave its app holding the microphone. When both sources stay quieter
  than speech for ten minutes, the recording stops.
- Manual Start, Pause, Resume, Stop, and Discard from the menu-bar panel. The next call can
  start while an earlier one is still being processed.
- Optional screenshots during a call, off by default. One picture of the screen is written to
  the call's `Screenshots` folder on a timer set in Settings (five seconds by default), at Full
  HD unless another size is chosen. Each frame is a file of its own, so a crash costs one photo
  rather than the recording. The switch beside Quit in the menu-bar panel turns them on during a
  call without changing the default for future calls.
- The microphone is chosen by name, or set to follow whichever input macOS is set to use. A call
  that finishes gives its audio back, unless Settings > General says to keep it.
- One-sided-call detection warns when the other side of the conversation was never captured.

**Updates**

- Call Recorder follows the releases of its own repository, at launch and on a step you choose,
  which is every six hours unless you change it. A newer one is downloaded, checked against the
  digest the release published, and unpacked beside the app, where the bundle inside it is checked
  again before it is trusted.
- The swap happens when the app quits, which is the one moment the bundle is not in use, so no
  recording is ever interrupted by an update. **Restart** in the same card installs a version that
  is already waiting and opens the app again; while a call is being recorded it waits for the call.
- The version that was working is kept in Application Support; **Settings > General > Updates**
  shows the state and can go back to it. Every step is written to
  `~/Library/Logs/CallRecorder/app-update.log`.

**Transcription**

- GigaAM Multilingual v2 (771M, FP16, MLX) runs locally on Apple Silicon in a Python environment
  the app keeps beside its models. It reads Russian, English, and mixed Russian + English calls in
  one pass; choose Automatic, Russian + English, or a single language in Settings > Models.
- A second reader can send each 16 kHz mono track to an OpenAI-compatible
  /v1/audio/transcriptions endpoint. It is off unless you choose Remote endpoint in Settings,
  Models, Speech reader; the token is kept in the Keychain, a failed endpoint falls back to the
  local model, and the call's metadata says which reader answered.
- A long call is read in pieces, so a meeting is never cut short by a token budget. A piece that
  loops instead of speaking is read again through a narrower window and dropped if it loops again.
- Output is cleaned for reading: no timestamps, no `[music]`-style annotations, one line per
  spoken turn.
- Copy Transcript can add the start time of every turn. The option in Settings > Models > Reading
  is off by default, and it also works for calls written before the option existed.
- The same sentence is written once. A chunk seam or a room echo that put the same words into a
  transcript twice is removed, and the copy that stays is the one said first.
- Each call produces a Markdown transcript in the recordings folder, named by date and time.

**Speakers**

- Local diarization through Nemotron 3 separates the recording into voices.
- Optional encrypted voice profiles: confirming a name teaches the voice, and later calls are
  suggested or named automatically. Voiceprints are stored in the macOS Keychain and are never
  part of transcripts, search, diagnostics, or MCP responses.
- Review Speakers shows transcript samples and playable excerpts for each unresolved voice, and
  a run of lines can be moved to a different person when one voice holds two speakers.

**Vocabulary**

- A glossary holds product names, people, and the ways the transcriber mishears them. Local
  transcription applies those replacements after transcription; when Remote endpoint is selected,
  participant names and the terms you use most are also sent as prompt hints.

**Library and Codex**

- Every transcript is indexed into a local Turso/libsql database with FTS5 (BM25) ranking and
  256-dimension vector embeddings from a local model that is downloaded once. Search is hybrid
  by default.
- The MCP server ships with the app and exposes 17 tools for calls, transcripts, participants,
  glossary, and speaker review. See [docs/mcp.md](docs/mcp.md).

**Operations**

- Menu-bar app; there is no window to keep open.
- The app updates itself too: a newer release is downloaded and checked in the background, and
  put in place when the app quits or at once when Restart is pressed, so the next launch is the
  new version.
- Models update themselves: the new file is downloaded beside the model in use, verified
  against a published SHA-256, swapped atomically, and the previous copy is kept for revert.
- Recovery tools: database check and backup, restore of working files, retry of failed calls,
  a redacted diagnostics bundle, and Copy Error Details on every failure surface.
- Audio is moved to a 24-hour "Recently Deleted" area only after the transcript and the search
  index are verified. Nothing is deleted silently.

## Screenshots

| | |
| --- | --- |
| ![The menu-bar panel while recording](docs/images/menu-bar-recording.png) | ![Recent calls in the menu-bar panel](docs/images/menu-bar-idle.png) |
| ![Participants settings](docs/images/settings-people.png) | ![Vocabulary settings](docs/images/settings-vocabulary.png) |
| ![Models settings](docs/images/settings-models.png) | ![The vocabulary editor](docs/images/editor-term.png) |

## Requirements

- Apple silicon Mac running macOS 15 (Sequoia) or newer.
- [Homebrew](https://brew.sh) package: `ffmpeg` (capture and conversion).
- Python 3.11 through 3.15, which the app uses once to build the environment the transcription
  model runs in. A Homebrew Python is the usual one: `brew install python3`.
- Optional, for speaker labels: a local Python environment with `pyannote.audio`, `librosa`, and
  `transformers` 5.18 or newer. The transcription model runs in the same environment when one is chosen.

## Install

### From a release

1. Download `CallRecorder-0.1.46.zip` from the
   [latest release](https://github.com/Rawgeek/call-recorder/releases/latest) and unzip it.
2. Move `Call Recorder.app` to `/Applications`.
3. First launch only: right-click the app and choose **Open**. The build is signed locally, not
   notarized by Apple, so a double-click shows a warning. After the first open, a normal
   double-click works.
4. Approve the macOS prompts: **Microphone** and **Screen & System Audio Recording**. The
   second permission is what records the other side of the call.
5. Open the menu-bar icon and choose **Settings**:
   - **Models**: set the speech runtime up, then download the transcription model (`GigaAM
     Multilingual v2`, 1.5 GiB). The runtime is a Python environment the app keeps beside its
     models (`mlx`, `sentencepiece`, and `numpy`), and both halves run locally. A call waits for
     whichever half is missing, and the row says which one it is. Speech reader beside it can use
     a remote endpoint instead. When upgrading from a Qwen3-ASR build, download the new model and
     optionally delete `~/Library/Application Support/CallRecorder/models/mlx-community/Qwen3-ASR-1.7B-8bit` to
     reclaim disk space; historical transcript metadata stays intact.
   - **General**: choose the microphone or follow the system's own choice, the recordings folder
     (default `~/Desktop/Call Recordings`), whether recording starts when another app opens the
     microphone, whether a Mac with no audio input records the other side alone, whether the people
     on a call decide how many voices are separated, and whether a finished call keeps its audio.
   - **Participants**: add the people you meet with, and mark which one is you.
6. Leave **Start at login** on if you want it always available.

From 0.1.4 on, later versions install themselves: the check runs in the background, and the new
version is put in place when the app quits or when Restart is pressed, so there is no download and
no reinstall to do by hand.

A version that Settings calls ready is installed the next time the app is reopened. Nothing moves
while it runs. **Settings -> Updates -> Restart** closes the app and reopens the new version.

### From source

```sh
brew install ffmpeg bun
git clone https://github.com/Rawgeek/call-recorder.git
cd call-recorder
swift build -c release
```

Run it directly with `swift run CallRecorder`, or build a distributable bundle:

```sh
scripts/package-app.sh "dist/Call Recorder 0.1.4"
```

Packaging needs `bun` on `PATH` (or `CALL_RECORDER_BUN`). With no identity named the bundle is
signed ad-hoc, which needs no certificate, no keychain, and no password: that build runs on this
machine. Name the certificate the releases use,
`CALL_RECORDER_SIGNING_IDENTITY="Call Recorder Local Development"`, for a build that ships, or that
replaces an installed app without macOS asking for the microphone and screen-recording permissions
again. `CALL_RECORDER_SKIP_SIGNING=1` leaves the bundle unsigned, which is only for measuring a
build.

The JavaScript runtime, `bun` and the search dependencies, travels as one compressed archive of
about 36 MB. It is not inside the app: the app is 10 MB, and the archive is fetched once from the
release page, unpacked into Application Support, and kept there, so a Mac that has it can rebuild
the runtime without the network. The path Codex registers does not change, and Codex can fetch the
archive itself when it starts the MCP server with no app running.

Set `CALL_RECORDER_EMBED_RUNTIME=1` to package a self-contained app instead: the archive travels
inside the bundle, nothing is fetched, and that build needs no network.

### Speaker identification (optional)

The transcriber turns speech into words; it does not know who is speaking. Nemotron 3 Diarization says who
spoke when, the pyannote.audio community-1 embedder turns each of those voices into the profile a
name is matched against, and the app learns that profile when you confirm a name. All of it runs
on the Mac.

1. Accept the licence for `pyannote/speaker-diarization-community-1` on Hugging Face, and sign
   in once so a token is stored locally (`hf auth login`). Nemotron 3 Diarization is not gated
   and needs no licence.
2. Create a Python environment:

   ```sh
   python3 -m venv ~/pyannote-env
   ~/pyannote-env/bin/pip install pyannote.audio torch torchaudio librosa "transformers>=5.18"
   ```

   Nemotron 3 Diarization requires `transformers` 5.18 or newer (available directly from PyPI).

3. In the app: open **Review Speakers** (from the menu-bar panel, or **Settings -> Recovery ->
   Review Speakers...**), then **Speaker setup -> Choose Python Environment**, and select
   `~/pyannote-env/bin/python3`. Press **Check Speaker Setup**; the panel should report that
   the local speaker model is ready. When the check answers that the models are not in the local
   Hugging Face cache, **Speaker setup -> Download Speaker Models...** fetches exactly the two
   pinned versions into that cache. Hovering the status chip reads the check's own sentence, which
   names the model, the package, or the environment that is missing.

   The environment chosen here is also the one the transcription model runs in, so **Settings ->
   Models** offers to install the transcription packages into it when they are missing.

If a call comes out with one person as two voices, or two people as one, Review Speakers shows how
many voices the call was separated into, and separates it again with the number you count. A
number you count is answered by the count-aware pyannote.audio separator, which is slower than the
separation a call is recorded with; **Settings -> General -> Separate voices by the people on the
call** asks that same separator for the number of people on the call.

Without this step the app still transcribes everything, with speakers shown as Speaker 1,
Speaker 2, and so on.

## Connect Codex (MCP)

The app ships an MCP server so Codex can search transcripts, read calls, manage participants
and vocabulary, and review speakers:

```sh
codex mcp add call-recorder -- "/Applications/Call Recorder.app/Contents/Resources/indexer/bun" "/Applications/Call Recorder.app/Contents/Resources/indexer/mcp-server.js"
codex mcp list
```

Restart Codex after adding the server so it loads the tools. The full tool list, the write
model, and example prompts are in [docs/mcp.md](docs/mcp.md).

## Where your files live

| Path | Contents |
| --- | --- |
| `~/Desktop/Call Recordings` | Transcripts (`<date-time>.md`) and a small metadata file per call. A call recorded with screenshots keeps them in its own `Screenshots` folder, named by their place on the recording's clock. The folder is configurable. |
| `~/Library/Application Support/CallRecorder/calls.db` | The local library: calls, participants, glossary, transcripts, search index. |
| `~/Library/Application Support/CallRecorder/models` | The downloaded transcription model (GigaAM Multilingual v2) and the embedding model search uses. |
| `~/Library/Application Support/CallRecorder/python` | The Python environment the transcription model runs in, built from the Mac's own Python and the pinned MLX packages. |
| `~/Library/Application Support/CallRecorder/runtime` | The JavaScript runtime the search index and the MCP server run on, unpacked from the app once per version. |
| `~/Library/Application Support/CallRecorder/Recently Deleted` | Working folders kept for 24 hours after a call is finished or discarded. |
| `~/Library/Application Support/CallRecorder/Speaker Samples` | Short clips cut for speaker review, with the silence removed. Kept for a fortnight. |
| `~/Library/Application Support/CallRecorder/voiceprints` | The voice-profile key a development run uses, so that no keychain dialog appears. The installed app keeps this key in the Keychain. |
| macOS Keychain | The encryption key for voice profiles. |

## Privacy

- Recording, screenshots, diarization, embedding, and search all run locally.
- Transcription stays on this Mac unless you choose Remote endpoint in Settings, Models, Speech
  reader. That choice uploads each recording's audio to the endpoint you name; nothing else is
  sent. The pane says so before the choice is made.
- No account, no telemetry, and no network call other than model downloads from the model host
  you configure and the speech endpoint you choose.
- Voice profiles are encrypted with a key in the macOS Keychain, and are excluded from
  transcripts, diagnostics, and MCP responses.
- The MCP server exposes read tools for everything, and write tools only for vocabulary,
  participant records, and queued speaker requests. It cannot start, stop, or delete a
  recording or transcript.

## How it works

```
microphone --------\
                    >-- capture -- finalize (ffmpeg) --+-- 16 kHz mono -- GigaAM v2  -- clean
system audio ------ /                                  |   (MLX, in pieces)      |   glossary fix
                                                       |                          v
                                                       |                transcript + metadata
                                                       v                          |
                                              Nemotron 3 diarization                  |
                                                       |                          v
                                                       v            Turso/libsql (chunks,
                                              speaker review  <----  FTS5 + vector index)
                                                                                 |
                                                                                 v
                                                                   MCP server for Codex
```

- **Capture**: microphone and system audio are recorded as separate sources, then mixed into
  one `call.m4a` during finalization.
- **Reading**: each track is converted to 16 kHz mono and read in pieces split on quiet boundaries
  (up to 20 seconds each). A piece that fails or loops is read again as both halves; one that loops
  twice is dropped and counted. A recording of silence answers with no words at all, which is how
  a call nobody spoke on is written no file.
- **Diarization**: Nemotron 3 splits speech into voices and the pyannote.audio embedder measures
  each of them; unmatched voices wait in Review Speakers.
- **Indexing**: the transcript is split into chunks; each chunk gets an embedding from the
  bundled local model and a row in the FTS5 index. Search ranks with BM25, vectors, or both.
- **Cleanup**: once the transcript and the index are verified and speaker review is settled,
  the working folder moves to Recently Deleted for 24 hours and is then purged.

## Development

```sh
swift build          # debug build
swift test           # 648 Swift tests
cd mcp && bun install && bun test    # 56 MCP tests, plus: bun run typecheck
```

A development run keeps its voice-profile key in a file instead of the keychain. Voice profiles are
sealed with a key that lives in a keychain item, and the keychain decides whether a program may read
one by the program's signature: a rebuild is a new program to it, so every start from the build
directory used to meet a password dialog with nothing on screen to explain it. The file is
`~/Library/Application Support/CallRecorder/voiceprints/embedding-key-v1`, which only this account
can read. It holds the key the installed app keeps in the keychain, because both programs read one
library: the first development run that finds profiles already sealed copies it out of the keychain,
which is the one time it asks, and every run after that reads the file. Set
`CALL_RECORDER_VOICEPRINT_KEY=keychain` for a run that should use the keychain throughout. The
installed app, which macOS recognises by the identity it was signed with, goes on using it.

Render every window to PNGs without packaging, signing, or installing:

```sh
scripts/preview.sh /tmp/call-recorder-preview
```

The renderer reads the real library by default, so review pictures show real data. To render
against a throwaway library instead, set `CALL_RECORDER_PREVIEW_HOME` to an empty directory.

The repository layout:

| Path | Contents |
| --- | --- |
| `Sources/CallRecorderApp` | Menu bar, capture, processing, settings, and review surfaces. |
| `Sources/CallRecorderCore` | Database, reducer, matchers, glossary correction, transcription boundaries. |
| `mcp/` | The MCP server and the transcript indexer (TypeScript, run by bun). |
| `scripts/` | Packaging, preview rendering, layout measurement, and glossary tooling. |
| `docs/` | Install guide, MCP guide, design contract, pitfalls, and screenshots. |

## Troubleshooting

See [INSTALL.md](INSTALL.md#10-troubleshooting) for the common failures: missing ffmpeg, no
system audio, a stuck transcription, an unavailable speaker environment, and database
recovery. Every error surface in the app also offers **Copy Error Details**, which is the most
useful thing to include in an issue. The [wiki](https://github.com/Rawgeek/call-recorder/wiki)
carries the same material in shorter form, with the install and MCP steps.

## Contributing

Issues and pull requests are welcome. Read [CONTRIBUTING.md](CONTRIBUTING.md) first; it
describes the build, the test suites, and the checks a change is expected to pass.

## License

MIT. See [LICENSE](LICENSE).

Call Recorder 0.1.45

Requirements
- Apple silicon Mac running macOS 15 or newer.
- Install local audio tools: brew install ffmpeg
- Install Python 3.10 through 3.14 (brew install python@3.14, or python.org). The app uses it
  once to build the environment the transcription model runs in, beside the app's own models.

Setup
1. Move Call Recorder.app to Applications.
2. Right-click the app and choose Open on first launch. This internal build is locally signed, not Apple-notarized.
3. Allow Microphone and Screen & System Audio Recording when macOS asks.
4. Open Settings > Models. Under Speech, press Set Up beside the speech runtime, then download the
   transcription model (GigaAM Multilingual v2, 1.5 GiB). The runtime is a Python environment
   built from Python 3.10 through 3.14 on this Mac (`mlx`, `sentencepiece`, and `numpy`); both
   halves run locally, and a call waits for whichever half is missing. The indexer runtime, about
   36 MB, is fetched the same way. Upgrading from a Qwen3-ASR build keeps old transcripts intact
   and leaves the previous weights under ~/Library/Application Support/CallRecorder/models so you
   can remove them manually once the new model is installed.
5. Open Settings > General and choose the microphone to record.
6. In Settings > Participants, choose the person speaking into that microphone. On a fresh
   install the app files your own voice under your macOS account name; change it there if
   you prefer another label.
7. Keep Start Call Recorder at login enabled for automatic launch.

Updates
- From this version on, Call Recorder checks its own repository at launch and every six hours.
- A newer release is downloaded and checked in the background, and installed when the app quits:
  the next time you open it, it is the new version. Nothing happens while a call is running.
- Settings > General > Updates shows the state, and keeps the version the update replaced so it
  can be put back. The log is at ~/Library/Logs/CallRecorder/app-update.log.

Queued calls process in the background, so the next recording can start immediately.
Automatic recording leaves out apps that are not calls (the voice recorder, dictation, the
system assistant), sets aside a recording shorter than 30 seconds instead of transcribing it,
stops one that reaches 180 minutes, and stops one whose tracks stay quieter than speech for ten
minutes. Settings > General turns each of those off, and a recording started by hand is outside
all four.
The same sentence reaches the model twice when chunks overlap or the microphone hears the
speakers; the repeat is removed as the call is transcribed, so a transcript holds it once.
Microphone and system audio are captured separately. Each available source is read locally by
GigaAM Multilingual v2, which handles Russian, English, and Russian + English calls in one pass, or
by an OpenAI-compatible endpoint chosen under Settings > Models > Speech reader. A missing source
does not discard the other one. A long call is split on quiet boundaries into pieces of up to
twenty seconds, so it is never cut short by a token budget.
The menu shows the five latest calls; select a completed call to copy its transcript.
The app fetches its own JavaScript runtime once and unpacks it into Application Support. That
takes a minute on a slow line, happens once, and the archive is kept so it never happens twice.

Speaker identification
- Remote voices remain Speaker 1, Speaker 2, etc. unless a safe match is available.
- Review Speakers is nonblocking: Likely Name is only a suggestion; Confirm enrolls that
  voice, while Keep Unknown stores no name.
- Only explicit confirmations train a profile. Automatic matches never train themselves.
- Voiceprints are AES-GCM encrypted locally with a key in macOS Keychain. They are never
  returned by MCP, diagnostics, transcript search, or logs.
- Participant editor shows No Profile, Learning, or Ready. Reset is recoverable for 24 hours.
- Unresolved speaker evidence and source audio stay local until Confirm or Keep
  Unknown, then normal recoverable cleanup runs.

Optional local speaker runtime
Speaker separation uses Nemotron 3 Diarization with the pyannote.audio community-1 embedder,
locally. If it is unavailable, transcription still finishes with anonymous labels. Speaker
separation and transcription share one Python environment: the app uses the one chosen in Speaker
setup, or its own at
  ~/Library/Application Support/CallRecorder/python/bin/python3
which it builds when the transcription model is set up.
No call audio leaves the Mac unless Remote endpoint is chosen in Settings > Models > Speech
reader. That choice uploads each track to the endpoint you name. The environment needs
pyannote.audio, libraries for the mel filter bank (librosa), and transformers 5.18, which is not on
PyPI yet. Both models are downloaded once, after accepting the
pyannote/speaker-diarization-community-1 license and signing in to Hugging Face.

If an operation fails, copy its error details or use Settings > Recovery to retry,
check or back up the database, and export a redacted diagnostics bundle. A failure while
unpacking the runtime is written to ~/Library/Logs/CallRecorder/indexer-runtime.log, and
Settings > Models reports it under Components.

After a transcript and search index are verified, working audio moves to Recently Deleted
for 24 hours. The desktop retains the compact Markdown transcript; private normalized
metadata is retained only to support speaker corrections and reindexing.

Recordings, screenshot folders, transcripts, glossary data, participant profiles, and multilingual
search embeddings stay on this Mac. The search indexer is included in the app.

Optional Codex MCP
After moving the app to Applications, run:
codex mcp add call-recorder -- "/Applications/Call Recorder.app/Contents/Resources/indexer/bun" "/Applications/Call Recorder.app/Contents/Resources/indexer/mcp-server.js"
Restart Codex once so it loads the 17-tool schema including speaker review,
mapping, and quality tools.

import CallRecorderCore
import Foundation
import Testing
@testable import CallRecorderApp

/// What the transcription script answers with, as the app reads it.
///
/// The shape is the contract between the Python the app runs and the Swift that reads it: a change
/// on either side stops a call from being read, so it is checked here rather than only on a call.
@Suite("Transcription output")
struct LocalTranscriptDecodingTests {
    private let sample = """
    {
      "language": "auto",
      "detectedLanguage": "",
      "duration": 25.75,
      "segments": [
        { "start": 0.0, "end": 25.75, "text": "Так, начинаем обзор. Первое решение — тарифная карта." }
      ],
      "dropped": 1,
      "generationTokens": 730,
      "seconds": 27.2
    }
    """

    @Test("a reading the script wrote decodes into placed pieces")
    func decodesScriptOutput() throws {
        let document = try JSONDecoder().decode(
            LocalTranscriptDocument.self,
            from: Data(sample.utf8)
        )

        #expect(document.detectedLanguage == "")
        #expect(document.dropped == 1)
        #expect(document.segments.count == 1)
        #expect(document.segments[0].start == 0)
        #expect(document.segments[0].end == 25.75)
        #expect(document.segments[0].text.contains("тарифная карта"))
    }

    @Test("a language the model named or inferred is what the transcript says it was read in")
    func namesTheDetectedLanguage() throws {
        // A named language on the transcript is what the header prints and what later stages read.
        #expect(TranscriptLanguage.naming(requested: "auto", text: "Привет, как дела") == "ru")
        #expect(TranscriptLanguage.naming(requested: "auto", text: "Hello there") == "en")
        // A mixed-language setting falls back to inferring the dominant script from the words.
        #expect(TranscriptLanguage.naming(requested: "ru-en", text: "Привет, deploy готов") == "ru")
        #expect(TranscriptLanguage.naming(requested: "ru-en", text: "Hello team, ready") == "en")
        // A single named language is the answer, whatever the words look like.
        #expect(TranscriptLanguage.naming(requested: "ru", text: "Hello there") == "ru")
    }

    @Test("local language normalization preserves supported codes and mixtures, falling back to auto")
    func normalizesLocalLanguagePreferences() {
        #expect(TranscriptLanguage.localLanguage(for: "auto") == "auto")
        #expect(TranscriptLanguage.localLanguage(for: "") == "auto")
        #expect(TranscriptLanguage.localLanguage(for: "ru") == "ru")
        #expect(TranscriptLanguage.localLanguage(for: "EN") == "en")
        #expect(TranscriptLanguage.localLanguage(for: "ru-en") == "ru-en")
        #expect(TranscriptLanguage.localLanguage(for: "en-ru") == "en-ru")
        #expect(TranscriptLanguage.localLanguage(for: "ru-ru") == "ru")
        // Legacy or remote-only languages unsupported by GigaAM-Multilingual-v2 fall back to auto.
        #expect(TranscriptLanguage.localLanguage(for: "uk") == "auto")
        #expect(TranscriptLanguage.localLanguage(for: "tr") == "auto")
        #expect(TranscriptLanguage.localLanguage(for: "cs") == "auto")
        #expect(TranscriptLanguage.localLanguage(for: "ru-uk") == "auto")
    }

    @Test("remote-only languages stay selectable and preserved when switching between readers")
    func remoteOnlyLanguagesStaySelectableAndPreserved() {
        let codes = Set(ModelSettingsView.spokenLanguages.map(\.code))
        for code in ["ru-en", "en", "ru", "uk", "tr", "cs"] {
            #expect(codes.contains(code), "picker is missing \(code)")
        }

        // Switching readers must not overwrite a saved remote-only language preference, and the
        // Models pane explains the local fallback only while the local reader is active.
        var settings = AppSettings.default
        settings.transcriptionLanguage = "uk"
        settings.speechReader = .remote
        #expect(
            ModelSettingsView.localLanguageFallbackNote(
                for: settings.transcriptionLanguage,
                readerChoice: settings.speechReader
            ) == nil
        )

        settings.speechReader = .local
        #expect(settings.transcriptionLanguage == "uk")
        let localNote = ModelSettingsView.localLanguageFallbackNote(
            for: settings.transcriptionLanguage,
            readerChoice: settings.speechReader
        )
        #expect(localNote?.contains("detect automatically") == true)
        #expect(TranscriptLanguage.localLanguage(for: settings.transcriptionLanguage) == "auto")

        settings.speechReader = .remote
        #expect(settings.transcriptionLanguage == "uk")
        #expect(
            ModelSettingsView.localLanguageFallbackNote(
                for: settings.transcriptionLanguage,
                readerChoice: settings.speechReader
            ) == nil
        )
        #expect(
            ModelSettingsView.localLanguageFallbackNote(
                for: "ru-en",
                readerChoice: .local
            ) == nil
        )
    }
}

/// The rule the reader uses to decide that a piece of an answer is a loop.
///
/// A piece this calls a loop is read again through a narrower window and dropped when it loops a
/// second time, so the line this rule draws is the line between a piece a call keeps and a piece it
/// loses. The examples are answered by the shipping script, which needs no model for that.
@Suite("Transcription loop rule")
struct LocalSpeechLoopRuleTests {
    @Test("a phrase said three times is a loop, and a person repeating words is not")
    func answersTheBuiltInExamples() throws {
        let script = TestEnvironment.packageRoot
            .appending(path: "Sources/CallRecorderApp/gigaam_asr.py")
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/python3")
        process.arguments = ["-B", script.path, "--self-check"]
        // Simulate a launchd-style minimal PATH without Homebrew.
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        #expect(process.terminationStatus == 0)
        let answered = try #require(
            try JSONSerialization.jsonObject(with: data) as? [String: [String: Any]]
        )
        for (example, answer) in answered {
            #expect(answer["looping"] as? Bool == answer["expected"] as? Bool, "\(example)")
        }
        #expect(answered["a phrase three times and nothing else"]?["looping"] as? Bool == true)
        #expect(
            answered["a person agreeing six times in one breath"]?["looping"] as? Bool == false
        )
    }
}

/// What the reader does with a piece of a call it could not keep.
///
/// A piece the model raised on, looped on, or said nothing about is read again as both of its
/// halves, front first, and each half keeps the times it has in the call. The scenarios are
/// answered by the shipping script, which needs no model.
@Suite("Transcription retry rule")
struct LocalSpeechRetryRuleTests {
    struct Scenario: Decodable {
        let calls: [[Double]]
        let segments: [[Double]]
        let texts: [String]
        let unreadable: Int
        let failedAttempts: Int
        let dropped: Int
        let kept: Bool
    }

    private func scenarios() throws -> [String: Scenario] {
        let script = TestEnvironment.packageRoot
            .appending(path: "Sources/CallRecorderApp/gigaam_asr.py")
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/python3")
        process.arguments = ["-B", script.path, "--retry-check"]
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        #expect(process.terminationStatus == 0)
        return try JSONDecoder().decode([String: Scenario].self, from: data)
    }

    @Test("a piece that answers is read once, as the piece it is")
    func readsAWholePieceOnce() throws {
        let scenario = try #require(try scenarios()["a whole piece that answers is read once"])
        #expect(scenario.calls == [[0, 15]])
        #expect(scenario.segments == [[0, 15]])
        #expect(scenario.dropped == 0)
    }

    @Test("a piece that failed or looped is read as both halves, in the call's own time")
    func readsBothHalves() throws {
        let answered = try scenarios()
        for name in [
            "a whole piece that failed is read as both halves",
            "a whole piece that loops is read as both halves",
        ] {
            let scenario = try #require(answered[name], "\(name)")
            #expect(scenario.calls == [[0, 15], [0, 7.5], [7.5, 15]], "\(name)")
            #expect(scenario.segments == [[0, 7.5], [7.5, 15]], "\(name)")
            let starts = scenario.segments.map { $0[0] }
            #expect(starts == starts.sorted(), "\(name)")
        }
        #expect(answered["a whole piece that failed is read as both halves"]?.failedAttempts == 1)
        #expect(answered["a whole piece that loops is read as both halves"]?.unreadable == 1)
    }

    @Test("a half that failed keeps the half that answered")
    func keepsTheHalfThatAnswered() throws {
        let scenario = try #require(
            try scenarios()["a half that failed keeps the half that answered"]
        )
        #expect(scenario.calls == [[0, 15], [0, 7.5], [7.5, 15]])
        #expect(scenario.segments == [[7.5, 15]])
        #expect(scenario.texts == ["the second half of the piece"])
        #expect(scenario.failedAttempts == 2)
        #expect(scenario.dropped == 0)
    }

    @Test("a piece that said nothing is dropped rather than read as a fault")
    func keepsTheEmptyAnswer() throws {
        let scenario = try #require(
            try scenarios()["a whole piece that said nothing is read as both halves"]
        )
        #expect(scenario.calls == [[0, 15], [0, 7.5], [7.5, 15]])
        #expect(scenario.segments.isEmpty)
        #expect(scenario.unreadable == 0)
        #expect(scenario.failedAttempts == 0)
        #expect(scenario.dropped == 1)
    }

    @Test("every scenario answers the way the script says it should")
    func passesItsOwnCheck() throws {
        let answered = try scenarios()
        #expect(answered.count == 5)
        for (name, scenario) in answered {
            #expect(scenario.kept, "\(name)")
        }
    }

    @Test("retry halves preserve inner word timestamps offset to the call clock")
    func retryHalvesPreserveOffsetTimestamps() throws {
        let scriptDir = TestEnvironment.packageRoot
            .appending(path: "Sources/CallRecorderApp")
        let probe = """
        import json, sys
        sys.path.insert(0, sys.argv[1])
        import gigaam_asr
        decoder = gigaam_asr.ScriptedDecoder({
            (10.0, 25.0): RuntimeError("boom"),
            (10.0, 17.5): gigaam_asr.ScriptedAnswer("first", start=10.4, end=16.8),
            (17.5, 25.0): gigaam_asr.ScriptedAnswer("second", start=18.2, end=24.1),
        })
        reading = gigaam_asr.read_piece(decoder, 10.0, 25.0, index=1)
        print(json.dumps(reading.segments))
        """
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/python3")
        process.arguments = ["-B", "-c", probe, scriptDir.path]
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        #expect(process.terminationStatus == 0)
        let segments = try JSONDecoder().decode([LocalTranscriptDocument.Piece].self, from: data)
        #expect(segments.count == 2)
        #expect(segments[0].start == 10.4)
        #expect(segments[0].end == 16.8)
        #expect(segments[1].start == 18.2)
        #expect(segments[1].end == 24.1)
    }

    @Test("running the bundled script with -B writes no bytecode cache inside the package")
    func runningWithDashBWritesNoPycache() throws {
        let appDir = TestEnvironment.packageRoot
            .appending(path: "Sources/CallRecorderApp")
        let appPycache = appDir.appending(path: "__pycache__")
        let packagePycache = appDir.appending(path: "gigaam_mlx/__pycache__")
        try? FileManager.default.removeItem(at: appPycache)
        try? FileManager.default.removeItem(at: packagePycache)

        let script = appDir.appending(path: "gigaam_asr.py")
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/python3")
        process.arguments = ["-B", script.path, "--self-check"]
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()

        #expect(process.terminationStatus == 0)
        #expect(!FileManager.default.fileExists(atPath: appPycache.path))
        #expect(!FileManager.default.fileExists(atPath: packagePycache.path))

        // When the speech runtime is installed, also verify importing gigaam_mlx with -B writes no
        // bytecode cache inside the vendored package directory.
        if let runtimePython = TestEnvironment.speechRuntimePython {
            let importProcess = Process()
            importProcess.executableURL = runtimePython
            importProcess.arguments = [
                "-B",
                "-c",
                "import sys; sys.path.insert(0, sys.argv[1]); import gigaam_mlx",
                appDir.path,
            ]
            importProcess.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
            importProcess.standardOutput = Pipe()
            importProcess.standardError = Pipe()
            try importProcess.run()
            importProcess.waitUntilExit()

            #expect(importProcess.terminationStatus == 0)
            #expect(!FileManager.default.fileExists(atPath: packagePycache.path))
        }
    }
}

/// The engine, driven against the real model on audio this test makes.
///
/// A stub reader covers the transcriber's own work; this covers the other half of the contract:
/// the interpreter, the modules, the model folder, and the script, run the way a call runs them.
/// It is skipped on a Mac where the runtime or the model is not installed, which is every machine
/// that has not been set up for transcription yet.
@Suite("Transcription model", .enabled(if: TestEnvironment.canRunTranscriptionModel))
struct LocalSpeechEngineTests {
    @Test("the engine reads speech into words", .timeLimit(.minutes(3)))
    func readsGeneratedSpeech() async throws {
        let work = FileManager.default.temporaryDirectory
            .appending(path: "local-speech-engine-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        // Speech the machine makes, so the test carries no recording of anybody's call.
        let spoken = work.appending(path: "spoken.aiff")
        let say = Process()
        say.executableURL = TestEnvironment.speechSynthesiser
        say.arguments = [
            "-o", spoken.path,
            "The meeting starts at nine, and the warehouse report is on the table.",
        ]
        try say.run()
        say.waitUntilExit()
        try #require(say.terminationStatus == 0)

        let engine = try LocalSpeechEngineTestsSupport.engine()
        let transcript = try await engine.transcribe(
            audio: spoken,
            language: "en",
            hotwords: [],
            cancellation: nil
        )

        let text = transcript.text.lowercased()
        #expect(!transcript.segments.isEmpty)
        let expected = ["meeting", "nine", "warehouse", "report", "table"]
        let found = expected.filter { text.contains($0) }
        #expect(found.count >= 3, "read only \(found) from \(text.prefix(200))")
    }

    @Test("the engine treats silence as an empty transcript rather than a failure", .timeLimit(.minutes(2)))
    func readsSilenceAsEmpty() async throws {
        let work = FileManager.default.temporaryDirectory
            .appending(path: "local-speech-silence-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let silent = work.appending(path: "silent.wav")
        try RemoteSpeechRequest.silentWave(seconds: 2).write(to: silent)

        let engine = try LocalSpeechEngineTestsSupport.engine()
        let transcript = try await engine.transcribe(
            audio: silent,
            language: "auto",
            hotwords: [],
            cancellation: nil
        )

        #expect(transcript.segments.isEmpty)
    }
}

/// The engine reading a real recording, when one is named.
///
///   CALL_RECORDER_TRANSCRIBE_AUDIO=/path/to/track.m4a swift test --filter RealCallTests
@Suite("A real call", .enabled(if: TestEnvironment.canReadNamedRecording))
struct RealCallTests {
    @Test("the app's engine reads a named recording", .timeLimit(.minutes(30)))
    func readsNamedRecording() async throws {
        let audio = try #require(TestEnvironment.namedRecording, "name a recording to read")
        try #require(FileManager.default.fileExists(atPath: audio.path))

        let engine = try LocalSpeechEngineTestsSupport.engine()
        let started = Date()
        let transcript = try await engine.transcribe(
            audio: audio,
            language: "auto",
            hotwords: [],
            cancellation: nil
        )
        let seconds = Date().timeIntervalSince(started)
        let words = transcript.segments.reduce(0) { count, segment in
            count + segment.text.split(whereSeparator: { $0 == " " }).count
        }
        print(
            "READ \(audio.lastPathComponent): \(words) words in \(transcript.segments.count) "
                + "pieces, \(String(format: "%.1f", seconds))s, language \(transcript.language)"
        )
        if let last = transcript.segments.last {
            print("LAST \(last.endMs / 1000)s: \(last.text.suffix(160))")
        }
        #expect(!transcript.segments.isEmpty)
    }
}

/// The engine as the app wires it, for the suites outside the one that owns the helper.
enum LocalSpeechEngineTestsSupport {
    static func engine() throws -> LocalSpeechEngine {
        let script = try #require(
            {
                let url = TestEnvironment.packageRoot.appending(
                    path: "Sources/CallRecorderApp/gigaam_asr.py"
                )
                return FileManager.default.fileExists(atPath: url.path) ? url : nil
            }(),
            "the shipping script is in the checkout"
        )
        let model = try #require(TestEnvironment.transcriptionModel)
        let python = try #require(TestEnvironment.speechRuntimePython)
        let ffmpeg = try #require(ToolLocator.standard.locate("ffmpeg"))
        return LocalSpeechEngine(python: python, script: script, ffmpeg: ffmpeg, model: model)
    }
}

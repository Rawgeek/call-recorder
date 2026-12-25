import CallRecorderCore
import Foundation
import OSLog

/// Why a local call transcription could not complete.
enum LocalSpeechEngineError: LocalizedError {
    case runtimeMissing
    case modelMissing
    case scriptMissing
    case scriptFailed(String)
    case untimedTranscript

    var errorDescription: String? {
        switch self {
        case .runtimeMissing:
            "The speech runtime is missing. Install it in Settings, Models, Speech."
        case .modelMissing:
            "The GigaAM Multilingual v2 model is not installed. Download it in Settings, Models, Speech."
        case .scriptMissing:
            "The transcription script is missing from this build of the app."
        case .scriptFailed(let message):
            message.isEmpty ? "The transcription run failed." : message
        case .untimedTranscript:
            "The model read words but wrote no time for them, so they cannot be placed in the call."
        }
    }
}

/// What can read one track of a recording into words.
///
/// The transcriber talks to this rather than to the model itself, so the passes that clean and
/// write a transcript can be exercised without model weights on disk.
protocol SpeechReading: Sendable {
    /// Whether this reader consumes decoder prompt hints (`hotwords`).
    ///
    /// Local GigaAM ignores decoder prompt lists, so callers can skip computing usage-ranked
    /// hotwords when decoding locally.
    var usesPromptHints: Bool { get }

    func transcribe(
        audio: URL,
        language: String,
        hotwords: [String],
        cancellation: ProcessCancellation?
    ) async throws -> SpeechTranscript
}

extension SpeechReading {
    var usesPromptHints: Bool { true }
}

/// What the local transcription script answers with.
struct LocalTranscriptDocument: Decodable, Sendable {
    struct Piece: Decodable, Sendable {
        let start: Double
        let end: Double
        let text: String
    }

    let language: String
    let detectedLanguage: String?
    let duration: Double
    let segments: [Piece]
    let dropped: Int
    let seconds: Double
}

/// Reads recordings locally with GigaAM Multilingual v2 on Apple MLX.
///
/// The model runs in the Python environment beside the app's models using the vendored MIT
/// `gigaam_mlx` inference package bundled with the app. Audio is converted to 16 kHz mono PCM WAV
/// first via Call Recorder's resolved `ffmpeg` binary, so the Python script never relies on
/// `ffmpeg` in `PATH` and runs with `-B` so no bytecode caches are written inside the signed app
/// bundle.
actor LocalSpeechEngine: SpeechReading {
    /// What a transcript says this reader is. Written into the call's metadata.
    static let readerName = "GigaAM Multilingual v2"
    nonisolated var usesPromptHints: Bool { false }

    private var python: URL?
    private let script: URL?
    private let ffmpeg: URL?
    private let model: URL
    private let logger = Logger(subsystem: "local.callrecorder.app", category: "speech")

    init(python: URL?, script: URL?, ffmpeg: URL?, model: URL) {
        self.python = python
        self.script = script
        self.ffmpeg = ffmpeg
        self.model = model
    }

    /// Moves the reader onto another Python environment.
    func use(python: URL?) {
        self.python = python
    }

    /// Whether everything the run needs is in place.
    var isReady: Bool {
        guard let python, let script, let ffmpeg else { return false }
        return FileManager.default.isExecutableFile(atPath: python.path)
            && FileManager.default.fileExists(atPath: script.path)
            && FileManager.default.isExecutableFile(atPath: ffmpeg.path)
            && FileManager.default.fileExists(atPath: model.path)
    }

    func transcribe(
        audio: URL,
        language: String,
        hotwords: [String],
        cancellation: ProcessCancellation?
    ) async throws -> SpeechTranscript {
        guard let python, FileManager.default.isExecutableFile(atPath: python.path) else {
            throw LocalSpeechEngineError.runtimeMissing
        }
        guard let script else { throw LocalSpeechEngineError.scriptMissing }
        guard let ffmpeg else { throw LocalSpeechEngineError.runtimeMissing }
        guard FileManager.default.fileExists(atPath: model.path) else {
            throw LocalSpeechEngineError.modelMissing
        }

        let effectiveLanguage = TranscriptLanguage.localLanguage(for: language)

        let converted = try SpeechWaveConverter.convert(
            audio: audio,
            ffmpeg: ffmpeg,
            cancellation: cancellation
        )
        let work = converted.work
        let wave = converted.wave
        defer { try? FileManager.default.removeItem(at: work) }

        let output = work.appending(path: "transcript.json")
        let started = Date()
        let result = try ProcessRunner.runChecked(
            executable: python,
            arguments: [
                "-B",
                script.path,
                "--model", model.path,
                "--audio", wave.path,
                "--output", output.path,
                "--language", effectiveLanguage,
            ],
            cancellation: cancellation
        )
        guard FileManager.default.fileExists(atPath: output.path) else {
            throw LocalSpeechEngineError.scriptFailed(result.standardError)
        }
        let document = try JSONDecoder().decode(
            LocalTranscriptDocument.self,
            from: Data(contentsOf: output)
        )
        let segments = document.segments
            .map { piece in
                TranscriptSegment(
                    startMs: Int((piece.start * 1000).rounded()),
                    endMs: Int((piece.end * 1000).rounded()),
                    text: piece.text.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
            .filter { !$0.text.isEmpty }
        guard !segments.isEmpty else {
            let said = document.segments.map(\.text).joined()
            guard said.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw LocalSpeechEngineError.untimedTranscript
            }
            return SpeechTranscript(
                language: TranscriptLanguage.naming(requested: effectiveLanguage, text: ""),
                segments: [],
                reader: Self.readerName
            )
        }
        let text = segments.map(\.text).joined(separator: " ")
        logger.notice(
            """
            read \(audio.lastPathComponent, privacy: .public) in \
            \(Date().timeIntervalSince(started), privacy: .public)s into \
            \(segments.count, privacy: .public) pieces, \
            \(document.dropped, privacy: .public) dropped
            """
        )
        let named = document.detectedLanguage.flatMap { detected -> String? in
            let code = detected.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return code.count == 2 ? code : nil
        }
        return SpeechTranscript(
            language: named ?? TranscriptLanguage.naming(requested: effectiveLanguage, text: text),
            segments: segments,
            reader: Self.readerName
        )
    }
}

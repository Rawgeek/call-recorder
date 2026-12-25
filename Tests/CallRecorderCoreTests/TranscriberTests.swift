import CallRecorderCore
import Foundation
import Testing
@testable import CallRecorderApp

/// A reader that answers from a table instead of from a model.
///
/// The transcriber's own work is what these tests are about: two tracks merged in order, the
/// glossary applied before anything is written, a loop refused, and an existing file left alone.
/// None of that needs two and a half gigabytes of weights, so the reader is a stub and the audio
/// is a file with a byte in it.
private final class HotwordRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [[String]] = []

    func record(_ hotwords: [String]) {
        lock.lock()
        recorded.append(hotwords)
        lock.unlock()
    }

    var all: [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

private struct FakeReader: SpeechReading {
    /// What each track answers with, by file name. A name that is not here reads as empty.
    var answers: [String: [TranscriptSegment]]
    var language: String = "ru"
    var reader: String? = nil
    var failure: (any Error)?
    var usesPromptHints: Bool = true
    var hotwordRecorder: HotwordRecorder? = nil

    func transcribe(
        audio: URL,
        language: String,
        hotwords: [String],
        cancellation: ProcessCancellation?
    ) async throws -> SpeechTranscript {
        hotwordRecorder?.record(hotwords)
        if let failure { throw failure }
        return SpeechTranscript(
            language: language == "auto" ? self.language : language,
            segments: answers[audio.lastPathComponent] ?? [],
            reader: reader
        )
    }
}

private func makeCallDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "transcriber-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for name in ["system.m4a", "microphone.m4a", "call.m4a"] {
        try Data([0x00]).write(to: directory.appending(path: name))
    }
    return directory
}

@Suite("Transcriber")
struct TranscriberTests {
    @Test("two tracks are read and saved as one transcript")
    func mergesTwoTracks() async throws {
        let directory = try makeCallDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reader = FakeReader(answers: [
            "system.m4a": [
                TranscriptSegment(startMs: 0, endMs: 4_000, text: "Так, начинаем.")
            ],
            "microphone.m4a": [
                TranscriptSegment(startMs: 1_000, endMs: 3_000, text: "Да, я на месте.")
            ],
        ])

        let transcript = try await Transcriber(engine: reader).transcribe(
            callID: CallID(rawValue: UUID()),
            audio: directory.appending(path: "call.m4a"),
            modelID: LocalSpeechEngine.readerName,
            participants: [],
            glossary: [],
            directory: directory
        )

        // Both sides are in the file, and the microphone is named as the local speaker rather
        // than left as a voice the diarization would have to find.
        #expect(transcript.text.contains("начинаем"))
        #expect(transcript.text.contains("на месте"))
        let document = try JSONDecoder().decode(
            NormalizedTranscript.self,
            from: Data(contentsOf: directory.appending(path: "transcript.json"))
        )
        #expect(document.model == LocalSpeechEngine.readerName)
        #expect(document.segments.contains { $0.source == .microphone })
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: "transcript.md").path))
    }

    @Test("the reader that answered is written into the call's metadata")
    func namesTheReader() async throws {
        let directory = try makeCallDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reader = FakeReader(
            answers: [
                "system.m4a": [
                    TranscriptSegment(startMs: 0, endMs: 4_000, text: "Remote words.")
                ],
                "microphone.m4a": [
                    TranscriptSegment(startMs: 1_000, endMs: 3_000, text: "Local words.")
                ],
            ],
            reader: "Remote endpoint (large-v3)"
        )

        let transcript = try await Transcriber(engine: reader).transcribe(
            callID: CallID(rawValue: UUID()),
            audio: directory.appending(path: "call.m4a"),
            modelID: LocalSpeechEngine.readerName,
            participants: [],
            glossary: [],
            directory: directory
        )

        let document = try JSONDecoder().decode(
            NormalizedTranscript.self,
            from: Data(contentsOf: directory.appending(path: "transcript.json"))
        )
        #expect(document.model == "Remote endpoint (large-v3)")
        #expect(transcript.model == "Remote endpoint (large-v3)")
    }

    @Test("the glossary is applied before anything is written")
    func correctsTheGlossary() async throws {
        let directory = try makeCallDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reader = FakeReader(answers: [
            "system.m4a": [
                TranscriptSegment(startMs: 0, endMs: 2_000, text: "Груз для Глобекс готов.")
            ]
        ])
        let term = GlossaryTerm(
            id: GlossaryTermID(rawValue: UUID()),
            preferred: "Globex",
            aliases: ["Глобекс"]
        )

        _ = try await Transcriber(engine: reader).transcribe(
            callID: CallID(rawValue: UUID()),
            audio: directory.appending(path: "call.m4a"),
            modelID: LocalSpeechEngine.readerName,
            participants: [],
            glossary: [term],
            directory: directory
        )

        let markdown = try String(
            contentsOf: directory.appending(path: "transcript.md"),
            encoding: .utf8
        )
        #expect(markdown.contains("Globex"))
        #expect(!markdown.contains("Глобекс"))
    }

    @Test("a reading that loops is refused instead of saved")
    func refusesALoop() async throws {
        let directory = try makeCallDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let looped = (0..<40).map { index in
            TranscriptSegment(startMs: index * 1_000, endMs: index * 1_000 + 900, text: "с с с с")
        }
        let reader = FakeReader(answers: ["system.m4a": looped])

        await #expect(throws: TranscriberError.self) {
            try await Transcriber(engine: reader).transcribe(
                callID: CallID(rawValue: UUID()),
                audio: directory.appending(path: "call.m4a"),
                modelID: LocalSpeechEngine.readerName,
                participants: [],
                glossary: [],
                directory: directory
            )
        }
        #expect(
            !FileManager.default.fileExists(atPath: directory.appending(path: "transcript.json").path)
        )
    }

    @Test("a looping microphone keeps the system track")
    func keepsSystemTrackWhenMicrophoneLoops() async throws {
        let directory = try makeCallDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let looped = (0..<40).map { index in
            TranscriptSegment(startMs: index * 1_000, endMs: index * 1_000 + 900, text: "с с с с")
        }
        let reader = FakeReader(answers: [
            "system.m4a": [
                TranscriptSegment(startMs: 0, endMs: 4_000, text: "Так, начинаем.")
            ],
            "microphone.m4a": looped,
        ], reader: "Remote endpoint (large-v3)")

        let transcript = try await Transcriber(engine: reader).transcribe(
            callID: CallID(rawValue: UUID()),
            audio: directory.appending(path: "call.m4a"),
            modelID: "Qwen3-ASR 1.7B",
            participants: [],
            glossary: [],
            directory: directory
        )

        #expect(transcript.model == "Remote endpoint (large-v3)")
        #expect(transcript.text.contains("начинаем"))
        #expect(!transcript.text.contains("с с с с"))
        let document = try JSONDecoder().decode(
            NormalizedTranscript.self,
            from: Data(contentsOf: directory.appending(path: "transcript.json"))
        )
        #expect(document.model == transcript.model)
        #expect(document.segments.allSatisfy { $0.source != .microphone })
    }

    @Test("a looping system track keeps the microphone")
    func keepsMicrophoneWhenSystemLoops() async throws {
        let directory = try makeCallDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let looped = (0..<40).map { index in
            TranscriptSegment(startMs: index * 1_000, endMs: index * 1_000 + 900, text: "с с с с")
        }
        let reader = FakeReader(answers: [
            "system.m4a": looped,
            "microphone.m4a": [
                TranscriptSegment(startMs: 0, endMs: 3_000, text: "Да, я на месте.")
            ],
        ])

        let transcript = try await Transcriber(engine: reader).transcribe(
            callID: CallID(rawValue: UUID()),
            audio: directory.appending(path: "call.m4a"),
            modelID: "Qwen3-ASR 1.7B",
            participants: [],
            glossary: [],
            directory: directory
        )

        #expect(transcript.text.contains("на месте"))
        #expect(!transcript.text.contains("с с с с"))
        let document = try JSONDecoder().decode(
            NormalizedTranscript.self,
            from: Data(contentsOf: directory.appending(path: "transcript.json"))
        )
        #expect(document.segments.allSatisfy { $0.source == .microphone })
    }

    @Test("a loop on both sides is still refused")
    func refusesWhenBothSidesLoop() async throws {
        let directory = try makeCallDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let looped = (0..<40).map { index in
            TranscriptSegment(startMs: index * 1_000, endMs: index * 1_000 + 900, text: "с с с с")
        }
        let reader = FakeReader(answers: [
            "system.m4a": looped,
            "microphone.m4a": looped,
        ])

        await #expect(throws: TranscriberError.self) {
            try await Transcriber(engine: reader).transcribe(
                callID: CallID(rawValue: UUID()),
                audio: directory.appending(path: "call.m4a"),
                modelID: "Qwen3-ASR 1.7B",
                participants: [],
                glossary: [],
                directory: directory
            )
        }
        #expect(
            !FileManager.default.fileExists(atPath: directory.appending(path: "transcript.json").path)
        )
    }

    @Test("a failed reading writes nothing")
    func failedReadingWritesNothing() async throws {
        let directory = try makeCallDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reader = FakeReader(answers: [:], failure: LocalSpeechEngineError.runtimeMissing)

        await #expect(throws: (any Error).self) {
            try await Transcriber(engine: reader).transcribe(
                callID: CallID(rawValue: UUID()),
                audio: directory.appending(path: "call.m4a"),
                modelID: LocalSpeechEngine.readerName,
                participants: [],
                glossary: [],
                directory: directory
            )
        }
        #expect(
            !FileManager.default.fileExists(atPath: directory.appending(path: "transcript.md").path)
        )
    }

    @Test("transcript files that are already there are left alone")
    func keepsExistingFiles() async throws {
        let directory = try makeCallDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let callID = CallID(rawValue: UUID())
        let document = NormalizedTranscript(
            callId: callID.rawValue.uuidString,
            language: "ru",
            model: "Qwen3-ASR 1.7B",
            participants: [],
            glossary: [],
            segments: [TranscriptSegment(startMs: 0, endMs: 1_000, text: "Уже прочитано.")]
        )
        let encoder = JSONEncoder()
        try encoder.encode(document).write(to: directory.appending(path: "transcript.json"))
        try Data("# Meeting Transcript\n".utf8).write(to: directory.appending(path: "transcript.md"))

        let transcript = try await Transcriber(engine: FakeReader(answers: [:])).transcribe(
            callID: callID,
            audio: directory.appending(path: "call.m4a"),
            modelID: LocalSpeechEngine.readerName,
            participants: [],
            glossary: [],
            directory: directory
        )

        #expect(transcript.text.contains("Уже прочитано"))
        // Historical transcripts preserve the reader metadata written when they were transcribed.
        #expect(transcript.model == "Qwen3-ASR 1.7B")
    }

    @Test("the names and terms given to the reader lead with the people on the call")
    func hotwordsLeadWithNames() {
        let participants = [
            Participant(id: ParticipantID(rawValue: UUID()), name: "Arcady"),
            Participant(id: ParticipantID(rawValue: UUID()), name: "Elizaveta"),
        ]
        let terms = [
            GlossaryTerm(id: GlossaryTermID(rawValue: UUID()), preferred: "Globex", aliases: []),
            GlossaryTerm(id: GlossaryTermID(rawValue: UUID()), preferred: "3PL", aliases: []),
        ]

        let hotwords = PromptBuilder.hotwords(participants: participants, glossary: terms)

        #expect(hotwords.first == "Arcady")
        #expect(hotwords.contains("Elizaveta"))
        #expect(hotwords.contains("Globex"))
        #expect(hotwords.count == Set(hotwords.map { $0.lowercased() }).count)
    }

    @Test("post-decode glossary correction rewrites aliased participant names")
    func glossaryCorrectsParticipantAliases() async throws {
        let directory = try makeCallDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reader = FakeReader(answers: [
            "system.m4a": [
                TranscriptSegment(startMs: 0, endMs: 3_000, text: "Аркадий и Стасик проверили релиз.")
            ]
        ])
        let participantTerm = GlossaryTerm(
            id: GlossaryTermID(rawValue: UUID()),
            preferred: "Stas",
            aliases: ["Стасик"]
        )

        _ = try await Transcriber(engine: reader).transcribe(
            callID: CallID(rawValue: UUID()),
            audio: directory.appending(path: "call.m4a"),
            modelID: LocalSpeechEngine.readerName,
            participants: [Participant(id: ParticipantID(rawValue: UUID()), name: "Stas")],
            glossary: [participantTerm],
            directory: directory
        )

        let markdown = try String(
            contentsOf: directory.appending(path: "transcript.md"),
            encoding: .utf8
        )
        #expect(markdown.contains("Stas"))
        #expect(!markdown.contains("Стасик"))
    }

    @Test("transcript.json records only glossary terms surviving in the final cleaned transcript")
    func jsonRecordsOnlyRelevantSurvivingGlossaryTerms() async throws {
        let directory = try makeCallDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reader = FakeReader(
            answers: [
                "system.m4a": [
                    TranscriptSegment(startMs: 0, endMs: 2_000, text: "Globexx shipped the order."),
                    // This artifact line is discarded, so VAT must not end up in glossary metadata.
                    TranscriptSegment(startMs: 2_000, endMs: 3_000, text: "VAT (VAT)"),
                ]
            ],
            reader: "Remote endpoint (large-v3)"
        )
        let globex = GlossaryTerm(
            id: GlossaryTermID(rawValue: UUID()),
            preferred: "Globex",
            aliases: ["Globexx"]
        )
        let vat = GlossaryTerm(
            id: GlossaryTermID(rawValue: UUID()),
            preferred: "VAT",
            aliases: []
        )
        let unused = GlossaryTerm(
            id: GlossaryTermID(rawValue: UUID()),
            preferred: "UnrelatedTerm",
            aliases: []
        )

        _ = try await Transcriber(engine: reader).transcribe(
            callID: CallID(rawValue: UUID()),
            audio: directory.appending(path: "call.m4a"),
            modelID: LocalSpeechEngine.readerName,
            participants: [],
            glossary: [globex, vat, unused],
            directory: directory
        )

        let document = try JSONDecoder().decode(
            NormalizedTranscript.self,
            from: Data(contentsOf: directory.appending(path: "transcript.json"))
        )
        #expect(document.glossary.map(\.preferred) == ["Globex"])
        #expect(document.model == "Remote endpoint (large-v3)")

        // An empty/silent call records an empty glossary array rather than dumping the store.
        let silentDirectory = try makeCallDirectory()
        defer { try? FileManager.default.removeItem(at: silentDirectory) }
        _ = try await Transcriber(engine: FakeReader(answers: [:])).transcribe(
            callID: CallID(rawValue: UUID()),
            audio: silentDirectory.appending(path: "call.m4a"),
            modelID: LocalSpeechEngine.readerName,
            participants: [],
            glossary: [globex, vat, unused],
            directory: silentDirectory
        )
        let silentDoc = try JSONDecoder().decode(
            NormalizedTranscript.self,
            from: Data(contentsOf: silentDirectory.appending(path: "transcript.json"))
        )
        #expect(silentDoc.glossary.isEmpty)
    }

    @Test("CallPipeline ranks remote hotwords by usage, excludes absent attendees, and skips hints locally")
    func pipelineHotwordSelectionAndLocalSkip() async throws {
        let dbPath = FileManager.default.temporaryDirectory
            .appending(path: "pipeline-hotwords-\(UUID().uuidString).db").path
        defer { try? FileManager.default.removeItem(atPath: dbPath) }
        let store = try CallStore(path: dbPath)
        try await store.migrate()

        let local = try await store.upsertParticipant(name: "Sam")
        let attendee = try await store.upsertParticipant(name: "Dana")
        _ = try await store.upsertParticipant(name: "Nora Vance")
        let rareTerm = try await store.upsertGlossaryTerm(preferred: "AlphaTerm", aliases: [])
        let hotTerm = try await store.upsertGlossaryTerm(preferred: "ZetaTerm", aliases: [])
        let absentTerm = try await store.upsertGlossaryTerm(preferred: "Nora Vance", aliases: ["Nora"])

        // Seed history where ZetaTerm and absent Nora Vance appear often, AlphaTerm never.
        let priorCall = CallID(rawValue: UUID())
        try await store.createCall(.started(id: priorCall, at: Date(timeIntervalSince1970: 1_800_000_000)))
        try await store.saveTranscript(
            TranscriptRecord(
                callID: priorCall,
                language: "en",
                model: "gigaam",
                text: "ZetaTerm and Nora Vance came up.",
                markdownPath: "/tmp/prior.md",
                jsonPath: "/tmp/prior.json"
            ),
            queueIndexing: false
        )

        let pipeline = CallPipeline(
            store: store,
            finalizer: MediaFinalizer(
                ffmpeg: URL(filePath: "/usr/bin/true"),
                ffprobe: URL(filePath: "/usr/bin/true")
            )
        )
        let remoteDir = try makeCallDirectory()
        defer { try? FileManager.default.removeItem(at: remoteDir) }
        let remoteCallID = CallID(rawValue: UUID())
        try await store.createCall(.started(id: remoteCallID, at: Date(timeIntervalSince1970: 1_800_000_100)))
        let remoteRecorder = HotwordRecorder()
        let remoteReader = FakeReader(
            answers: ["system.m4a": [TranscriptSegment(startMs: 0, endMs: 1_000, text: "Hello.")]],
            usesPromptHints: true,
            hotwordRecorder: remoteRecorder
        )

        _ = try await pipeline.transcribe(
            callID: remoteCallID,
            audio: remoteDir.appending(path: "call.m4a"),
            modelID: LocalSpeechEngine.readerName,
            participantIDs: [attendee.id],
            localParticipantID: local.id,
            glossary: [rareTerm, hotTerm, absentTerm],
            directory: remoteDir,
            queueIndexing: false,
            using: Transcriber(engine: remoteReader)
        )

        let sent = try #require(remoteRecorder.all.first)
        // Attendees come first, ZetaTerm outranks unused AlphaTerm, and absent Nora Vance is omitted.
        #expect(sent.contains("Sam"))
        #expect(sent.contains("Dana"))
        #expect(!sent.contains("Nora Vance"))
        let zetaIndex = try #require(sent.firstIndex(of: "ZetaTerm"))
        let alphaIndex = try #require(sent.firstIndex(of: "AlphaTerm"))
        #expect(zetaIndex < alphaIndex)

        // When a reader ignores prompt hints (like LocalSpeechEngine), no hints are passed.
        let localDir = try makeCallDirectory()
        defer { try? FileManager.default.removeItem(at: localDir) }
        let localCallID = CallID(rawValue: UUID())
        try await store.createCall(.started(id: localCallID, at: Date(timeIntervalSince1970: 1_800_000_200)))
        let localRecorder = HotwordRecorder()
        let localReader = FakeReader(
            answers: ["system.m4a": [TranscriptSegment(startMs: 0, endMs: 1_000, text: "Hello.")]],
            usesPromptHints: false,
            hotwordRecorder: localRecorder
        )
        _ = try await pipeline.transcribe(
            callID: localCallID,
            audio: localDir.appending(path: "call.m4a"),
            modelID: LocalSpeechEngine.readerName,
            participantIDs: [attendee.id],
            localParticipantID: local.id,
            glossary: [rareTerm, hotTerm, absentTerm],
            directory: localDir,
            queueIndexing: false,
            using: Transcriber(engine: localReader)
        )
        #expect(localRecorder.all.first == [])
    }

    @Test("absent attendees keep exact alias correction but are excluded from fuzzy guessing")
    func absentAttendeeExactVersusFuzzyScope() async throws {
        let directory = try makeCallDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let attendee = Participant(id: ParticipantID(rawValue: UUID()), name: "Dana")
        let absent = Participant(id: ParticipantID(rawValue: UUID()), name: "Meller")
        let exactAbsent = GlossaryTerm(
            id: GlossaryTermID(rawValue: UUID()),
            preferred: "Meller",
            aliases: ["Mellar"]
        )
        let activeDomain = GlossaryTerm(
            id: GlossaryTermID(rawValue: UUID()),
            preferred: "CartRover",
            aliases: []
        )
        let reader = FakeReader(
            answers: [
                "system.m4a": [
                    TranscriptSegment(
                        startMs: 0,
                        endMs: 3_000,
                        // "Mellar" is an explicit alias -> still corrected even though Meller is absent.
                        // "Miller" is only a 1-edit fuzzy near-miss -> must NOT be guessed for absent Meller.
                        text: "CartRover heard from Mellar, and Miller checked the build."
                    )
                ]
            ],
            reader: "Remote endpoint (large-v3)"
        )

        let record = try await Transcriber(engine: reader).transcribe(
            callID: CallID(rawValue: UUID()),
            audio: directory.appending(path: "call.m4a"),
            modelID: LocalSpeechEngine.readerName,
            participants: [attendee],
            glossary: [exactAbsent, activeDomain],
            directory: directory,
            participantDirectory: [attendee, absent]
        )

        #expect(record.text == "CartRover heard from Meller, and Miller checked the build.")
        #expect(record.model == "Remote endpoint (large-v3)")
    }

    @Test("rendered markdown timestamps appear once per paragraph and folding keeps spoken clocks")
    func markdownTimestampsAppearOnlyAtParagraphStart() {
        let sam = Participant(id: ParticipantID(rawValue: UUID()), name: "Sam")
        let longChunk = String(repeating: "word ", count: 120).trimmingCharacters(in: .whitespaces)
        let transcript = SpeechTranscript(
            language: "en",
            segments: [
                TranscriptSegment(startMs: 0, endMs: 2_000, text: "First sentence.", speakerName: "Sam"),
                TranscriptSegment(startMs: 2_000, endMs: 4_000, text: "Second sentence.", speakerName: "Sam"),
                TranscriptSegment(startMs: 5_000, endMs: 7_000, text: longChunk, speakerName: "Sam"),
                TranscriptSegment(startMs: 8_000, endMs: 10_000, text: longChunk, speakerName: "Sam"),
                TranscriptSegment(startMs: 12_000, endMs: 14_000, text: "Reply here.", speakerName: "Dana"),
            ]
        )

        let stamped = TranscriptRenderer.markdown(
            transcript: transcript,
            participants: [sam],
            timestamps: true
        )
        // First two Sam segments fold into one paragraph with only the opening [00:00:00] stamp.
        #expect(stamped.contains("**Sam**: [00:00:00] First sentence. Second sentence."))
        #expect(!stamped.contains("[00:00:02]"))
        // The second long chunk crosses the 900-char paragraph ceiling and gets its own opening stamp.
        #expect(stamped.contains("**Sam**: [00:00:08] \(longChunk)"))
        // Speaker change gets its own opening stamp.
        #expect(stamped.contains("**Dana**: [00:00:12] Reply here."))

        // Untimestamped rendering has no timestamps at all and still folds consecutive turns.
        let plain = TranscriptRenderer.markdown(
            transcript: transcript,
            participants: [sam],
            timestamps: false
        )
        #expect(plain.contains("**Sam**: First sentence. Second sentence."))
        #expect(!plain.contains("[00:"))

        // Shared foldingSpeakerTurns never strips spoken clock references from saved transcripts.
        let spokenClock = "**Sam**: First line.\n\n**Sam**: [10:00:00] was the target."
        let folded = TranscriptRenderer.foldingSpeakerTurns(spokenClock)
        #expect(folded.text == "**Sam**: First line. [10:00:00] was the target.")
    }
}

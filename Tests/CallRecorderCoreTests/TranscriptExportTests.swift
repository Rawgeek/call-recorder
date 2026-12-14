import Foundation
import Testing
@testable import CallRecorderApp
@testable import CallRecorderCore

@Suite("Exported transcript timestamps")
struct TranscriptExportTests {
    private let saved = """
        # Meeting Transcript

        Participants: Sam

        **Sam**: Hello.

        **Nora**: Hi.

        **Sam**: Bye.
        """

    private var normalizedJSON: Data {
        get throws {
            let document = NormalizedTranscript(
                callId: UUID().uuidString,
                language: "en",
                model: "small",
                participants: [
                    ParticipantMetadata(id: UUID().uuidString, name: "Sam"),
                    ParticipantMetadata(id: UUID().uuidString, name: "Nora"),
                ],
                glossary: [],
                segments: [
                    TranscriptSegment(
                        startMs: 63_000,
                        endMs: 64_000,
                        text: "Hello.",
                        speakerIndex: 0,
                        source: .system,
                        speakerName: "Sam"
                    ),
                    TranscriptSegment(
                        startMs: 65_000,
                        endMs: 66_000,
                        text: "Hi.",
                        speakerIndex: 1,
                        source: .system,
                        speakerName: "Nora"
                    ),
                    TranscriptSegment(
                        startMs: 70_000,
                        endMs: 71_000,
                        text: "Bye.",
                        speakerIndex: 0,
                        source: .system,
                        speakerName: "Sam"
                    ),
                ]
            )
            return try JSONEncoder().encode(document)
        }
    }

    @Test("an export without times is the saved markdown unchanged")
    func exportWithoutTimesIsUnchanged() throws {
        let exported = TranscriptExport.text(
            storedMarkdown: saved,
            normalizedJSON: try normalizedJSON,
            addsTimestamps: false
        )

        #expect(exported == saved)
    }

    @Test("an export with times puts every turn's start before its words")
    func exportWithTimesNamesEveryTurn() throws {
        let exported = try #require(
            TranscriptExport.text(
                storedMarkdown: saved,
                normalizedJSON: try normalizedJSON,
                addsTimestamps: true
            )
        )

        #expect(exported.contains("# Meeting Transcript"))
        #expect(exported.contains("Participants: Sam"))
        #expect(exported.contains("**Sam**: [00:01:03] Hello."))
        #expect(exported.contains("**Nora**: [00:01:05] Hi."))
        #expect(exported.contains("**Sam**: [00:01:10] Bye."))
    }

    @Test("a timed turn keeps a line of its own, so its time can be scanned")
    func timedTurnsAreNotFolded() throws {
        let exported = try #require(
            TranscriptExport.text(
                storedMarkdown: saved,
                normalizedJSON: try normalizedJSON,
                addsTimestamps: true
            )
        )
        let lines = exported.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }

        #expect(lines.contains("**Sam**: [00:01:03] Hello."))
        #expect(lines.contains("**Nora**: [00:01:05] Hi."))
        #expect(lines.contains("**Sam**: [00:01:10] Bye."))
    }

    @Test("a missing markdown file is rebuilt from the saved segments")
    func missingMarkdownIsRebuilt() throws {
        let exported = try #require(
            TranscriptExport.text(
                storedMarkdown: nil,
                normalizedJSON: try normalizedJSON,
                addsTimestamps: true
            )
        )

        #expect(exported.contains("Participants: Sam, Nora"))
        #expect(exported.contains("**Sam**: [00:01:03] Hello."))
    }

    @Test("a checkpoint with no segments cannot erase the saved words")
    func emptyCheckpointKeepsTheSavedTranscript() throws {
        let empty = NormalizedTranscript(
            callId: UUID().uuidString,
            language: "en",
            model: "small",
            participants: [],
            glossary: [],
            segments: []
        )
        let exported = TranscriptExport.text(
            storedMarkdown: saved,
            normalizedJSON: try JSONEncoder().encode(empty),
            addsTimestamps: true
        )

        #expect(exported == saved)
    }

    @Test("turns a saved paragraph folded together are exported as separate timed lines")
    func foldedTurnsBecomeSeparateTimedLines() throws {
        let document = NormalizedTranscript(
            callId: UUID().uuidString,
            language: "en",
            model: "small",
            participants: [ParticipantMetadata(id: UUID().uuidString, name: "Sam")],
            glossary: [],
            segments: [
                TranscriptSegment(
                    startMs: 4_000,
                    endMs: 5_000,
                    text: "The first point.",
                    speakerIndex: 0,
                    source: .system,
                    speakerName: "Sam"
                ),
                TranscriptSegment(
                    startMs: 9_000,
                    endMs: 10_000,
                    text: "And the second.",
                    speakerIndex: 0,
                    source: .system,
                    speakerName: "Sam"
                ),
            ]
        )
        let exported = try #require(
            TranscriptExport.text(
                storedMarkdown: "# Meeting Transcript\n\nParticipants: Sam\n\n"
                    + "**Sam**: The first point. And the second.\n",
                normalizedJSON: try JSONEncoder().encode(document),
                addsTimestamps: true
            )
        )

        let lines = exported.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(lines.contains("**Sam**: [00:00:04] The first point."))
        #expect(lines.contains("**Sam**: [00:00:09] And the second."))
    }
}

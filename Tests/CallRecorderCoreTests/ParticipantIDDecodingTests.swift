import CallRecorderCore
import Foundation
import Testing

@Suite("Participant identifier decoding")
struct ParticipantIDDecodingTests {
    private let identifier = "12345678-1234-4321-8765-123456789ABC"

    @Test("the identifier written by this app is read")
    func readsTheKeyedShape() throws {
        let json = #"{"rawValue":"12345678-1234-4321-8765-123456789ABC"}"#
        let decoded = try JSONDecoder().decode(ParticipantID.self, from: Data(json.utf8))
        #expect(decoded.rawValue.uuidString == identifier)
    }

    @Test("a transcript that holds the identifier as text is still read")
    func readsAPlainUUIDString() throws {
        let json = #""12345678-1234-4321-8765-123456789ABC""#
        let decoded = try JSONDecoder().decode(ParticipantID.self, from: Data(json.utf8))
        #expect(decoded.rawValue.uuidString == identifier)
    }

    @Test("a segment with the identifier as text does not make the transcript unreadable")
    func readsASegmentWithAPlainIdentifier() throws {
        let json = #"""
            {
              "startMs": 10,
              "endMs": 20,
              "text": "Hello.",
              "participantID": "12345678-1234-4321-8765-123456789ABC",
              "speakerName": "Анна",
              "source": "microphone"
            }
            """#
        let decoded = try JSONDecoder().decode(TranscriptSegment.self, from: Data(json.utf8))
        #expect(decoded.participantID?.rawValue.uuidString == identifier)
        #expect(decoded.speakerName == "Анна")
        #expect(decoded.source == .microphone)
    }
}

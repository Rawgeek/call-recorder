import CallRecorderCore
import Foundation

/// The text Copy Transcript hands to another app.
///
/// A saved transcript is rendered when it is written, so a choice about exported times has to be
/// applied to a file written earlier. The normalized JSON keeps the start of every segment, which
/// is enough to render the same words again with the time each turn began. The saved header stays
/// as it is: the people on the call are the ones the file already names, and rebuilding that line
/// from stored metadata would let an older list rewrite what the transcript says.
enum TranscriptExport {
    static func text(
        storedMarkdown: String?,
        normalizedJSON: Data?,
        addsTimestamps: Bool
    ) -> String? {
        if let storedMarkdown, !addsTimestamps { return storedMarkdown }
        guard
            let normalizedJSON,
            let document = try? JSONDecoder().decode(
                NormalizedTranscript.self, from: normalizedJSON
            ),
            !document.segments.isEmpty
        else { return storedMarkdown }
        // A checkpoint can hold segments that are all markers. Rendering them would leave a header
        // with no turns, which is worse than the file the person already has.
        guard document.segments.contains(where: { !TranscriptRenderer.clean($0.text).isEmpty })
        else { return storedMarkdown }

        let transcript = SpeechTranscript(
            language: document.language,
            segments: document.segments
        )
        let rendered = TranscriptRenderer.markdown(
            transcript: transcript,
            participants: document.participants.compactMap { participant(from: $0) },
            timestamps: addsTimestamps,
            // A time belongs to the turn it starts. Folding the next turn into the same paragraph
            // would leave its time in the middle of the text, where a reader cannot scan a column
            // of times or match a line to the recording.
            foldsSpeakerTurns: !addsTimestamps
        )
        guard let storedMarkdown else { return rendered }
        // A header with no body (or a file with no header at all) has no safe place to splice the
        // new body into. The rendered transcript is then the whole answer, header included.
        guard TranscriptRenderer.spokenTextStart(in: storedMarkdown) != nil else { return rendered }
        return TranscriptRenderer.replacingBody(
            of: storedMarkdown,
            with: TranscriptRenderer.body(of: rendered)
        )
    }

    private static func participant(from metadata: ParticipantMetadata) -> Participant? {
        guard let id = UUID(uuidString: metadata.id) else { return nil }
        return Participant(id: ParticipantID(rawValue: id), name: metadata.name)
    }
}

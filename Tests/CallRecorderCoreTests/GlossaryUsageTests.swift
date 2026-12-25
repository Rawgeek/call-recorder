import Foundation
import Testing
@testable import CallRecorderCore

@Suite("Glossary usage ranking")
struct GlossaryUsageTests {
    private func term(_ preferred: String, aliases: [String] = []) -> GlossaryTerm {
        GlossaryTerm(id: GlossaryTermID(rawValue: UUID()), preferred: preferred, aliases: aliases)
    }

    @Test("terms used in recent transcripts come first")
    func ranksByRecentUse() {
        let terms = [term("Alpha"), term("Beta"), term("Gamma")]

        let ranked = GlossaryUsage.ranked(terms, usageCounts: ["gamma": 7, "alpha": 2])

        #expect(ranked.map(\.preferred) == ["Gamma", "Alpha", "Beta"])
    }

    @Test("terms that spell a participant name are listed separately")
    func findsTermsThatNameParticipants() {
        let terms = [term("Sam", aliases: ["Samuel"]), term("Globex"), term("Pat", aliases: ["Priya (Pat)"])]
        let participants = [Participant(id: ParticipantID(rawValue: UUID()), name: "Priya (Pat)")]

        let named = GlossaryUsage.namingParticipants(terms, participants: participants)

        // The participant is "Priya (Pat)", and the term "Pat" carries that alias.
        #expect(named.map(\.preferred) == ["Pat"])
    }

    @Test("an unused glossary keeps alphabetical order so the list does not jump around")
    func keepsAlphabeticalOrderWithoutUsage() {
        let terms = [term("Zulu"), term("alfa"), term("Mike")]

        let ranked = GlossaryUsage.ranked(terms, usageCounts: [:])

        #expect(ranked.map(\.preferred) == ["alfa", "Mike", "Zulu"])
    }

    @Test("absent directory participants are excluded without dropping unrelated domain terms")
    func excludesAbsentParticipantsStrictly() {
        let present = Participant(id: ParticipantID(rawValue: UUID()), name: "Alex Kim")
        let absentFull = Participant(id: ParticipantID(rawValue: UUID()), name: "Dana Holt")
        let absentNick = Participant(id: ParticipantID(rawValue: UUID()), name: "Priya (Pat)")
        let directory = [present, absentFull, absentNick]

        let terms = [
            term("Alex Kim", aliases: ["Alex K"]),
            term("Dana Holt", aliases: ["Dana"]),
            term("Pat", aliases: ["Priya (Pat)"]),
            term("Holt Logistics", aliases: ["Holt"]),
            term("Globex", aliases: ["Globexx"]),
        ]

        let scoped = GlossaryUsage.excludingAbsentParticipants(
            terms,
            present: [present],
            participantDirectory: directory
        )

        // Present attendee and domain term sharing a surname word stay; absent attendee entries go.
        #expect(scoped.map(\.preferred) == ["Alex Kim", "Holt Logistics", "Globex"])
    }

    @Test("promptTermIDs, hotwords, and remotePrompt agree on limits, ranking, and directory scope")
    func promptSelectionAndBudgetStayInSync() {
        let local = Participant(id: ParticipantID(rawValue: UUID()), name: "Sam")
        let absent = Participant(id: ParticipantID(rawValue: UUID()), name: "Nora Vance")
        let directory = [local, absent]

        let absentTerm = term("Nora Vance", aliases: ["Nora"])
        let frequent = term("CartRover", aliases: [])
        let longTerms = (0..<50).map { term("LongVocabularyTerm\($0)") }
        let glossary = [absentTerm, frequent] + longTerms
        let usage = ["cartrover": 9, "nora vance": 50]

        let hotwords = PromptBuilder.hotwords(
            participants: [local],
            glossary: glossary,
            usageCounts: usage,
            participantDirectory: directory
        )
        let ids = PromptBuilder.promptTermIDs(
            participants: [local],
            glossary: glossary,
            usageCounts: usage,
            participantDirectory: directory
        )
        let prompt = PromptBuilder.remotePrompt(from: hotwords)

        #expect(hotwords.first == "Sam")
        #expect(hotwords.dropFirst().first == "CartRover")
        #expect(!hotwords.contains("Nora Vance"))
        #expect(!ids.contains(absentTerm.id))
        #expect(ids.contains(frequent.id))
        // Every term in hotwords after the participant is reflected in promptTermIDs and prompt.
        #expect(ids.count == hotwords.count - 1)
        #expect(hotwords.count <= PromptBuilder.hotwordLimit)
        #expect(prompt.count <= PromptBuilder.remotePromptMaximumCharacters)
        #expect(prompt == hotwords.joined(separator: ", ") + ".")
    }
}

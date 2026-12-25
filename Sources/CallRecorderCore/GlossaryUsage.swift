import Foundation

/// Orders glossary terms by how much they help, and reports which of them name a person.
///
/// A working glossary is larger than the list the reader is given beside the audio, so the order
/// decides which terms reach it.
public enum GlossaryUsage {
    /// Terms ordered by recent use, then alphabetically so the order never jumps around.
    /// `usageCounts` is keyed by the lowercased ``GlossaryTerm/preferred`` spelling.
    public static func ranked(
        _ terms: [GlossaryTerm],
        usageCounts: [String: Int]
    ) -> [GlossaryTerm] {
        terms.sorted { left, right in
            let leftCount = usageCounts[left.preferred.lowercased()] ?? 0
            let rightCount = usageCounts[right.preferred.lowercased()] ?? 0
            if leftCount != rightCount { return leftCount > rightCount }
            return left.preferred.lowercased() < right.preferred.lowercased()
        }
    }

    /// Terms that spell a participant name. A misheard name is the most visible error in a
    /// meeting transcript, so these terms outrank everything else in the prompt.
    public static func namingParticipants(
        _ terms: [GlossaryTerm],
        participants: [Participant]
    ) -> [GlossaryTerm] {
        let names = Set(participants.map { $0.name.lowercased() })
        let nameWords = Set(
            participants.flatMap { $0.name.lowercased().split(separator: " ").map(String.init) }
        )
        return terms.filter { term in
            ([term.preferred.lowercased()] + term.aliases.map { $0.lowercased() }).contains { spelling in
                names.contains(spelling) || nameWords.contains(spelling)
            }
        }
    }

    /// Removes glossary terms that only name people from `participantDirectory` who are not in
    /// `present`.
    ///
    /// Used for remote prompt hints and fuzzy matching so absent attendees neither consume prompt
    /// space nor cause unrelated words to be fuzzily rewritten to someone who was not on the call.
    /// Matching is strict (full name or parenthetical name) so domain terms sharing a single word
    /// with a person's name are preserved.
    public static func excludingAbsentParticipants(
        _ terms: [GlossaryTerm],
        present: [Participant],
        participantDirectory: [Participant]
    ) -> [GlossaryTerm] {
        guard !participantDirectory.isEmpty else { return terms }
        let presentIDs = Set(present.map(\.id))
        let presentKeys = Set(present.flatMap { strictNameKeys(for: $0.name) })
        let absent = participantDirectory.filter { participant in
            !presentIDs.contains(participant.id)
                && !presentKeys.contains(GlossarySanitizer.folded(participant.name))
        }
        guard !absent.isEmpty else { return terms }
        let absentKeys = Set(absent.flatMap { strictNameKeys(for: $0.name) })
        return terms.filter { term in
            let spellings = ([term.preferred] + term.aliases).map(GlossarySanitizer.folded)
            let namesPresent = spellings.contains { presentKeys.contains($0) }
            if namesPresent { return true }
            return !spellings.contains { absentKeys.contains($0) }
        }
    }

    /// Full folded name plus explicit parenthetical nickname variants, e.g. `"Priya (Pat)"` yields
    /// `"priya (pat)"`, `"priya"`, and `"pat"`. Never splits ordinary `"First Last"` names into
    /// bare tokens so domain terms sharing a surname or common word stay untouched.
    private static func strictNameKeys(for name: String) -> [String] {
        let full = GlossarySanitizer.folded(name)
        guard !full.isEmpty else { return [] }
        var keys = [full]
        if let open = full.firstIndex(of: "("),
            let close = full[open...].firstIndex(of: ")"),
            open < close {
            let before = GlossarySanitizer.folded(String(full[..<open]))
            let inside = GlossarySanitizer.folded(String(full[full.index(after: open)..<close]))
            if !before.isEmpty { keys.append(before) }
            if !inside.isEmpty { keys.append(inside) }
        }
        return keys
    }
}

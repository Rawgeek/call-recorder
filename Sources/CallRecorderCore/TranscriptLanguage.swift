import Foundation

/// Names the language a transcript was read in.
///
/// The reader answers with the language it detected, and that answer is not always a code: the
/// script this app reads with reports the language it decided on, and an older one reported none at
/// all. The transcript still has to name a language: the header prints it, and later stages of the
/// pipeline read it. A language the setting named is the answer; when the setting asks the model,
/// the code it answered is used, and the script the words are written in is the fallback.
public enum TranscriptLanguage {
    /// The 21 language codes GigaAM Multilingual v2 accepts for conditioning.
    public static let supportedLocalLanguages: Set<String> = [
        "ru", "en", "kk", "ky", "uz", "be", "fr", "es", "ba", "ka", "hy",
        "ro", "tk", "az", "tg", "de", "it", "nl", "pl", "pt", "tt",
    ]

    /// The answers the app writes when no single language has been chosen.
    public static func asksTheModel(_ language: String) -> Bool {
        let code = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return code.isEmpty || code == "auto" || code == "unknown" || code.contains("-")
    }

    /// Normalizes a requested language preference for local GigaAM Multilingual v2 decoding.
    ///
    /// Accepts `"auto"`, any single supported code, or dash-joined mixtures such as `"ru-en"`.
    /// Legacy saved preferences outside the local model's 21 languages fall back to `"auto"`
    /// while leaving remote endpoint preferences untouched.
    public static func localLanguage(for requested: String) -> String {
        let cleaned = requested.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cleaned.isEmpty || cleaned == "auto" || cleaned == "unknown" {
            return "auto"
        }
        let parts = cleaned
            .split(separator: "-")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty, parts.allSatisfy({ supportedLocalLanguages.contains($0) }) else {
            return "auto"
        }
        var seen: Set<String> = []
        let ordered = parts.filter { seen.insert($0).inserted }
        return ordered.joined(separator: "-")
    }

    /// The language a transcript names.
    public static func naming(requested: String, text: String) -> String {
        if !asksTheModel(requested) {
            return String(requested.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased().prefix(2))
        }
        let cyrillic = text.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) }
        return cyrillic ? "ru" : "en"
    }
}

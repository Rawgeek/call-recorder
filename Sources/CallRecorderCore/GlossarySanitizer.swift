import Foundation

/// Lossless normalization for saved glossary entries.
///
/// Both the app store and the MCP server write to the same glossary table. Keeping whitespace
/// collapsing, diacritic/case-insensitive deduplication, and self-alias removal in one place
/// guarantees that saving a term from either surface produces the exact same stored aliases
/// without touching preferred-term lookup keys or stable identifiers.
public enum GlossarySanitizer {
    /// Collapses internal whitespace and trims the edges of a glossary spelling.
    public static func cleanedSpelling(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Canonical NFD diacritic-stripped lowercase key matching ``GlossaryCorrector`` and MCP.
    ///
    /// Canonical decomposition (NFD, not NFKD) strips combining accent marks such as `ó -> o` and
    /// `ё -> е` while keeping distinct symbols like `CO₂` vs `CO2` and `Straße` vs `Strasse`
    /// separate so valid spelling aliases are never discarded.
    public static func folded(_ value: String) -> String {
        let cleaned = cleanedSpelling(value)
        let stripped = cleaned.decomposedStringWithCanonicalMapping.unicodeScalars.filter {
            $0.properties.generalCategory != .nonspacingMark
        }
        return String(String.UnicodeScalarView(stripped))
            .precomposedStringWithCanonicalMapping
            .lowercased()
    }

    /// Removes blank entries, folded duplicates, and aliases that fold identically to `preferred`.
    ///
    /// ``GlossaryCorrector`` already drops aliases equal to their own preferred spelling as no-ops,
    /// so storing them only adds clutter. The first spelling of each distinct alias wins.
    public static func normalizeAliases(preferred: String, aliases: [String]) -> [String] {
        let foldedPreferred = folded(preferred)
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(aliases.count)
        for rawAlias in aliases {
            let cleaned = cleanedSpelling(rawAlias)
            guard !cleaned.isEmpty else { continue }
            let key = folded(cleaned)
            guard key != foldedPreferred, seen.insert(key).inserted else { continue }
            result.append(cleaned)
        }
        return result
    }
}

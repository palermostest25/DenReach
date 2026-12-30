import Foundation

public enum PasteRisk {
    /// Pasting this into a terminal would run something: it ends in, or contains, a newline.
    public static func trailingNewlines(_ s: String) -> Int { s.reversed().prefix { $0.isNewline }.count }
    public static func removingTrailingNewlines(_ s: String) -> String { String(s.dropLast(trailingNewlines(s))) }
    public static func needsPreview(_ s: String) -> Bool { s.contains(where: \.isNewline) }
    /// Escape sequences and other control characters never belong in inserted text. Tabs and newlines do.
    public static func cleaned(_ s: String) -> String {
        String(String.UnicodeScalarView(s.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || !($0.value < 0x20 || (0x7f...0x9f).contains($0.value))
        }))
    }
}

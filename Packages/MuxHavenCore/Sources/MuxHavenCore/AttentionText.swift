/// Cleans text that programs supply (titles, notifications, hook messages) before display.
public enum AttentionText {
    public static let maximumLength = 200

    /// Removes control and format characters (including bidi overrides and zero-width
    /// characters), then truncates to `maximumLength` characters.
    public static func sanitize(_ raw: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: raw.unicodeScalars.filter {
            let category = $0.properties.generalCategory
            return category != .control && category != .format
        })
        return String(String(scalars).prefix(maximumLength))
    }
}

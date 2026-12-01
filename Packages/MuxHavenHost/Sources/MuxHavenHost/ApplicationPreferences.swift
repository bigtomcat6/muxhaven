import Foundation
import MuxHavenCore

extension PreferencesStore {
    /// Resolves only the app-owned location; loading never creates the directory.
    public static func applicationStore(in applicationSupport: URL) -> PreferencesStore {
        PreferencesStore(directory: applicationSupport.appendingPathComponent("MuxHaven", isDirectory: true))
    }
}

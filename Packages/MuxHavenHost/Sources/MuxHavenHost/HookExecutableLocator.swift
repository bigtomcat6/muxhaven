import Foundation

/// No PATH search or process execution: bundled apps and development products are self-contained.
public enum HookExecutableLocator {
    public static func locate(for executable: URL?) -> URL? {
        guard let executable, executable.isFileURL, executable.host == nil || executable.host == "",
              executable.path.hasPrefix("/"), !executable.absoluteString.contains("%00") else { return nil }
        let directory = executable.deletingLastPathComponent()
        let contents = directory.deletingLastPathComponent()
        let hookDirectory = directory.lastPathComponent == "MacOS" && contents.lastPathComponent == "Contents"
            ? contents.appendingPathComponent("Helpers", isDirectory: true) : directory
        let hook = hookDirectory.appendingPathComponent("muxhaven-hook")
        // Resolve only the OS temporary-directory aliases, not links inside the app or build directory.
        let canonical = hookDirectory.resolvingSymlinksInPath().path
        let systemCanonical = hookDirectory.path.hasPrefix("/var/") || hookDirectory.path.hasPrefix("/tmp/")
            ? "/private" + hookDirectory.path : hookDirectory.path
        guard canonical == hookDirectory.path || canonical == systemCanonical,
              ZshIntegration.validHook(hook) else { return nil }
        return hook
    }
}

import Foundation

/// One launch-local directory with a fixed tui.js entry; never a server plugin.
public struct OpenCodePluginDirectory: Equatable, Sendable {
    public let url: URL
    public let source: Data
    public init(url: URL, source: Data) { self.url = url; self.source = source }
}

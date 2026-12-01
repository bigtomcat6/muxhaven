#if os(macOS)
import Foundation
import MuxHavenCore
import MuxHavenHost
import SQLite3

/// One desktop distribution tuple recorded with the Host build that was
/// activated from it. It is display metadata only; the Host build key and its
/// verified bundle identity remain the ownership authority.
struct HostDistributionCatalog: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        let key: HostBuildKey
        let order: HostDistributionOrder
    }

    private struct Lookup: Hashable, Sendable {
        let key: HostBuildKey
        let channel: String
    }

    static let empty = HostDistributionCatalog()

    private var orders: [Lookup: HostDistributionOrder]

    init(entries: [Entry] = []) {
        var orders: [Lookup: HostDistributionOrder] = [:]
        for entry in entries {
            orders[Lookup(key: entry.key, channel: entry.order.channel)] = entry.order
        }
        self.orders = orders
    }

    /// A key recorded in another channel or replaced by a newer build has no
    /// answer here. Callers must report unknown rather than borrowing the
    /// desktop or bundled support app version.
    func order(for key: HostBuildKey, channel: String) -> HostDistributionOrder? {
        orders[Lookup(key: key, channel: channel)]
    }
}

enum HostDistributionCatalogError: Error, Equatable, Sendable {
    case unavailable
    case malformed
}

/// Read-only view of the Host catalogue's `distribution_orders` high-water
/// rows. The catalogue itself is owned and written by the Host; this reader
/// only supplies the exact key/channel pair to Settings and never mutates it.
struct HostDistributionCatalogReader: Sendable {
    let databaseURL: URL

    init(databaseURL: URL) {
        self.databaseURL = databaseURL
    }

    /// The authenticated desktop namespace owns one private Host catalogue.
    /// `ManagedHostDirectory` is the same path the production composition uses;
    /// the database file name is part of the existing catalogue layout.
    static func production() -> HostDistributionCatalogReader? {
        guard let namespace = Bundle.main.bundleIdentifier,
              HostDeploymentNamespace.isSupported(namespace) else { return nil }
        let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        guard let directory = try? HostServicePaths.managedHostDirectory(
            namespace: namespace, base: applicationSupport) else { return nil }
        return HostDistributionCatalogReader(
            databaseURL: directory.appendingPathComponent("directory.sqlite"))
    }

    func read() throws -> HostDistributionCatalog {
        var database: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(databaseURL.path, &database, flags, nil) == SQLITE_OK,
              let database else {
            if let database { sqlite3_close(database) }
            throw HostDistributionCatalogError.unavailable
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 250)

        var statement: OpaquePointer?
        let query = "SELECT channel, key, major, minor, patch, build FROM distribution_orders"
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw HostDistributionCatalogError.unavailable
        }
        defer { sqlite3_finalize(statement) }

        var entries: [HostDistributionCatalog.Entry] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                guard let channelText = sqlite3_column_text(statement, 0),
                      let keyText = sqlite3_column_text(statement, 1) else {
                    throw HostDistributionCatalogError.malformed
                }
                let channel = String(cString: channelText)
                guard !channel.isEmpty, channel.utf8.count <= 256,
                      let key = try? HostBuildKey(rawValue: String(cString: keyText)),
                      let major = UInt(exactly: sqlite3_column_int64(statement, 2)),
                      let minor = UInt(exactly: sqlite3_column_int64(statement, 3)),
                      let patch = UInt(exactly: sqlite3_column_int64(statement, 4)),
                      let build = UInt(exactly: sqlite3_column_int64(statement, 5)) else {
                    throw HostDistributionCatalogError.malformed
                }
                entries.append(HostDistributionCatalog.Entry(
                    key: key,
                    order: HostDistributionOrder(channel: channel, major: major,
                                                 minor: minor, patch: patch, build: build)))
            case SQLITE_DONE:
                return HostDistributionCatalog(entries: entries)
            default:
                throw HostDistributionCatalogError.unavailable
            }
        }
    }
}

extension AppModel {
    /// Refresh the display-only distribution provenance from the Host
    /// catalogue. A missing catalogue or row stays unknown; it is never
    /// replaced by the desktop or bundled support app's Info.plist version.
    func refreshHostDistributionOrders() async {
        guard let reader = hostDistributionCatalogReader
                ?? HostDistributionCatalogReader.production() else {
            hostDistributionOrders = .empty
            return
        }
        do {
            hostDistributionOrders = try await Task.detached(priority: .utility) {
                try reader.read()
            }.value
        } catch {
            hostDistributionOrders = .empty
        }
    }

    func hostDistributionBuild(for summary: HostRuntimeSummary) -> String {
        guard let order = hostDistributionOrders.order(
            for: summary.runtime.key, channel: summary.runtime.namespace) else {
            return Strings.unknownBuild
        }
        return Self.hostDistributionBuild(order)
    }

    func hostExecutionDistributionBuild(for identity: RuntimeBuildIdentity?) -> String {
        guard let key = identity?.hostBuild?.key,
              let summary = hostRuntimes.first(where: { $0.runtime.key == key }) else {
            return Strings.unknownBuild
        }
        return hostDistributionBuild(for: summary)
    }

    private static func hostDistributionBuild(_ order: HostDistributionOrder) -> String {
        "\(order.major).\(order.minor).\(order.patch) (\(order.build))"
    }
}
#endif

import Foundation
import MuxHavenCore
#if canImport(Security)
import Darwin
import Security

/// How a support bundle's code signature was produced.
///
/// Only a genuine ad-hoc signature may enter the local development namespace.
/// A Developer ID signature chained to Apple is the only accepted production
/// publisher identity.
public enum HostCodeSignatureKind: Equatable, Sendable {
    case adHoc
    case developerID
}

/// The supported process architecture for a Host support executable. The
/// support app is distributed for Apple Silicon; an executable with another
/// architecture has no launch identity here.
public enum HostExecutableArchitecture: String, Equatable, Sendable {
    case arm64
}

/// The exact CodeDirectory identity of a verified executable.
///
/// `codeDirectoryHash` is Security's canonical arm64 CDHash: the
/// `kSecCodeInfoUnique` value used by the requirement language's `cdhash` fact,
/// rendered as 40 lowercase hexadecimal characters. A 32-byte SHA-256 value is
/// reduced to its canonical first 20 bytes when captured; other shapes fail
/// closed. Publisher and signing identifier alone do not identify one executable
/// build; this hash does.
public struct HostExecutableCodeIdentity: Equatable, Sendable {
    public let architecture: HostExecutableArchitecture
    public let codeDirectoryHash: String

    public init(architecture: HostExecutableArchitecture, codeDirectoryHash: String) {
        self.architecture = architecture
        self.codeDirectoryHash = codeDirectoryHash
    }

    /// Security's requirement `cdhash` fact accepts the 20-byte canonical hash.
    /// Reject unknown shapes rather than guessing at a weaker comparison.
    public var isWellFormed: Bool {
        guard architecture == .arm64 else { return false }
        guard codeDirectoryHash.utf8.count == 40 else { return false }
        let allowed = CharacterSet(charactersIn: "0123456789abcdef")
        return codeDirectoryHash.unicodeScalars.allSatisfy(allowed.contains)
    }
}

/// Signing information read from Security for one executable or bundle.
public struct HostCodeSignatureTrust: Equatable, Sendable {
    public let kind: HostCodeSignatureKind
    public let identifier: String
    public let teamIdentifier: String?

    public init(kind: HostCodeSignatureKind, identifier: String, teamIdentifier: String?) {
        self.kind = kind
        self.identifier = identifier
        self.teamIdentifier = teamIdentifier
    }
}

/// The main support app and its two nested executables. The nested signatures
/// must belong to the same publisher as the bundle that seals them, and the
/// Host executable carries the exact CodeDirectory identity authenticated at
/// the suspended launch boundary.
public struct HostSupportBundleTrust: Equatable, Sendable {
    public let main: HostCodeSignatureTrust
    public let hostExecutable: HostCodeSignatureTrust
    public let hookExecutable: HostCodeSignatureTrust
    public let hostExecutableIdentity: HostExecutableCodeIdentity

    public init(main: HostCodeSignatureTrust,
                hostExecutable: HostCodeSignatureTrust,
                hookExecutable: HostCodeSignatureTrust,
                hostExecutableIdentity: HostExecutableCodeIdentity) {
        self.main = main
        self.hostExecutable = hostExecutable
        self.hookExecutable = hookExecutable
        self.hostExecutableIdentity = hostExecutableIdentity
    }
}

/// An explicit Security signing requirement. The identifier is the exact signed
/// bundle identity, not a certificate display name or a caller-supplied value.
public struct HostCodeSignatureExpectation: Equatable, Sendable {
    /// Exact signed identifier for a bundle or main executable. Nested code has
    /// no stable identifier of its own, so it passes nil.
    public let identifier: String?
    public let kind: HostCodeSignatureKind
    public let teamIdentifier: String?

    public init(identifier: String?, kind: HostCodeSignatureKind, teamIdentifier: String?) {
        self.identifier = identifier
        self.kind = kind
        self.teamIdentifier = teamIdentifier
    }
}

public enum HostCodeSignatureError: Error, Equatable, Sendable {
    case invalidSignature
    case invalidRequirement
}

/// Kernel-attested identity of one local Unix-socket peer. The executable path
/// and CodeDirectory hash come from the peer's audit token, never from client
/// supplied paths or environment.
struct HostPeerCodeIdentity: Equatable, Sendable {
    let trust: HostCodeSignatureTrust
    let codeDirectoryHash: String
    let executable: URL
}

/// Permission details and redemption are restricted to the exact local desktop
/// application that installed this Host. The production identity is the shipped
/// Developer ID desktop; the development namespace is accepted only for an
/// ad-hoc App that actually contains this exact Host build (legacy bundle Host).
/// A staged standalone development Host has no colocated desktop evidence and
/// therefore exposes no GUI permission path.
public enum HostClaudePermissionPeerTrust {
    public static func authenticate(descriptor: Int32) -> Bool {
        #if canImport(Security)
        guard let namespace = deploymentNamespace(),
              let expectation = ownSupportExpectation(namespace: namespace) else { return false }
        guard let own = try? HostCodeSignatureVerifier.supportBundle(
            at: Bundle.main.bundleURL, expectation: expectation) else { return false }
        guard let peer = try? HostCodeSignatureVerifier.peerIdentity(descriptor: descriptor),
              peer.trust.identifier == namespace else { return false }
        switch namespace {
        case HostDeploymentNamespace.production:
            guard peer.trust.kind == .developerID,
                  let team = own.main.teamIdentifier, !team.isEmpty,
                  peer.trust.teamIdentifier == team else { return false }
            return (try? HostCodeSignatureVerifier.validatePeer(
                descriptor: descriptor,
                expected: HostCodeSignatureTrust(kind: .developerID,
                                                 identifier: namespace,
                                                 teamIdentifier: team),
                codeDirectoryHash: peer.codeDirectoryHash)) == true
        case HostDeploymentNamespace.development:
            guard peer.trust.kind == .adHoc else { return false }
            guard let installed = enclosingDesktopApp(),
                  installed.standardizedFileURL != Bundle.main.bundleURL.standardizedFileURL else {
                return false
            }
            // Only the exact legacy bundle Host is colocated with a desktop App.
            // A staged standalone development Host has no authenticated desktop
            // anchor and must leave the real TUI confirmation in place.
            let legacySupport = installed.appendingPathComponent(
                "Contents/Helpers/MuxHavenHostRuntime.app", isDirectory: true).standardizedFileURL
            guard legacySupport == Bundle.main.bundleURL.standardizedFileURL else { return false }
            // SecCodeCopyPath may name the desktop .app bundle itself rather than
            // its executable. Either form must still be the enclosing installed
            // App; the support app can never satisfy this.
            let peerBundle = peer.executable.standardizedFileURL
            guard peerBundle == installed.standardizedFileURL
                    || peerBundle == Bundle(url: installed)?.executableURL?.standardizedFileURL else {
                return false
            }
            let desktopExpectation = HostCodeSignatureExpectation(
                identifier: namespace, kind: .adHoc, teamIdentifier: nil)
            guard let desktop = try? HostCodeSignatureVerifier.codeIdentity(
                of: installed, expectation: desktopExpectation),
                desktop.codeDirectoryHash == peer.codeDirectoryHash,
                let key = own.main.identifier.split(separator: ".").last.map(String.init),
                let supportKey = try? HostBuildKey(rawValue: key) else { return false }
            let embedded = installed.appendingPathComponent(
                "Contents/Helpers/MuxHavenHostRuntime.app", isDirectory: true)
            let embeddedExpectation = HostCodeSignatureExpectation(
                identifier: namespace + ".hostruntime." + supportKey.rawValue,
                kind: .adHoc, teamIdentifier: nil)
            guard let embeddedTrust = try? HostCodeSignatureVerifier.supportBundle(
                at: embedded, expectation: embeddedExpectation),
                embeddedTrust.hostExecutableIdentity == own.hostExecutableIdentity,
                (try? HostCodeSignatureVerifier.validatePeer(
                    descriptor: descriptor,
                    expected: HostCodeSignatureTrust(kind: .adHoc,
                                                     identifier: namespace,
                                                     teamIdentifier: nil),
                    codeDirectoryHash: peer.codeDirectoryHash)) == true else { return false }
            return true
        default:
            return false
        }
        #else
        return false
        #endif
    }

    private static func deploymentNamespace() -> String? {
        guard Bundle.main.bundleURL.pathExtension == "app",
              let namespace = Bundle.main.object(
                forInfoDictionaryKey: "MuxHavenDeploymentNamespace") as? String,
              HostDeploymentNamespace.isSupported(namespace) else { return nil }
        return namespace
    }

    private static func ownSupportExpectation(namespace: String) -> HostCodeSignatureExpectation? {
        guard let identifier = Bundle.main.bundleIdentifier,
              identifier.hasPrefix(namespace + ".hostruntime.") else { return nil }
        return HostCodeSignatureExpectation(
            identifier: identifier,
            kind: namespace == HostDeploymentNamespace.production ? .developerID : .adHoc,
            teamIdentifier: nil)
    }

    /// The legacy bundle Host lives inside Desktop.app/Contents/Helpers. A
    /// staged managed Host has no enclosing App, so this returns nil and the
    /// development permission path is unavailable instead of invented.
    private static func enclosingDesktopApp() -> URL? {
        var candidate = Bundle.main.bundleURL
        while candidate.path != "/" {
            candidate.deleteLastPathComponent()
            if candidate.pathExtension == "app" { return candidate }
        }
        return nil
    }
}

/// Security is the authority for signature identity. Callers never classify a
/// signer by `codesign -dv` output such as `Authority=`.
public enum HostCodeSignatureVerifier {
    private static let adHocSignatureFlag: UInt32 = 0x2
    private static let developerIDMarkerOID = "1.2.840.113635.100.6.1.13"
    private static let machMagic64LittleEndian: UInt32 = 0xCFFA_EDFE
    private static let fatMagic: UInt32 = 0xCAFE_BABE
    private static let fatMagic64: UInt32 = 0xCAFE_BABF
    private static let arm64CPUType: UInt32 = 0x0100_000C

    /// Verifies a single code object against an exact identifier, signing class,
    /// and (when supplied) Team ID.
    public static func trust(of url: URL,
                             expectation: HostCodeSignatureExpectation) throws -> HostCodeSignatureTrust {
        try trust(of: url, identifier: expectation.identifier,
                  kind: expectation.kind, teamIdentifier: expectation.teamIdentifier)
    }

    /// Verifies a signed desktop bundle. The desktop is the trust root for its
    /// own support candidates: its identity must be the existing production
    /// identifier and an Apple-anchored Developer ID signature.
    public static func desktopPublisher(at bundle: URL) throws -> String {
        let trust = try trust(of: bundle,
                              identifier: HostDeploymentNamespace.production,
                              kind: .developerID,
                              teamIdentifier: nil)
        guard let team = trust.teamIdentifier, !team.isEmpty else {
            throw HostCodeSignatureError.invalidSignature
        }
        return team
    }

    /// Verifies a support app and both nested executables. Nested signatures must
    /// have the same signing class and publisher Team ID as the app. The Host
    /// executable's arm64 CodeDirectory hash is captured during this same static
    /// verification interval so launch authorization never comes from a later
    /// pathname lookup.
    public static func supportBundle(at bundle: URL,
                                     expectation: HostCodeSignatureExpectation) throws -> HostSupportBundleTrust {
        let main = try verifiedCode(of: bundle, identifier: expectation.identifier,
                                    kind: expectation.kind,
                                    teamIdentifier: expectation.teamIdentifier)
        let nestedExpectation = HostCodeSignatureExpectation(
            identifier: nil,
            kind: main.trust.kind,
            teamIdentifier: main.trust.teamIdentifier)
        let hostURL = bundle.appendingPathComponent("Contents/MacOS/muxhaven-host")
        let host = try verifiedCode(of: hostURL,
                                    identifier: nil,
                                    kind: main.trust.kind,
                                    teamIdentifier: main.trust.teamIdentifier,
                                    architecture: .arm64)
        try requireARM64Code(at: hostURL)
        let hook = try verifiedCode(of: bundle.appendingPathComponent("Contents/Helpers/muxhaven-hook"),
                                    identifier: nestedExpectation.identifier,
                                    kind: nestedExpectation.kind,
                                    teamIdentifier: nestedExpectation.teamIdentifier)
        let identity = HostExecutableCodeIdentity(architecture: .arm64,
                                                  codeDirectoryHash: host.codeDirectoryHash)
        guard identity.isWellFormed else { throw HostCodeSignatureError.invalidSignature }
        return HostSupportBundleTrust(main: main.trust,
                                      hostExecutable: host.trust,
                                      hookExecutable: hook.trust,
                                      hostExecutableIdentity: identity)
    }

    /// Authenticates the actual code loaded by an exclusively owned, still
    /// suspended child. Security checks the dynamic code object against the
    /// production/development requirement and compares its loaded arm64
    /// CodeDirectory hash with the identity captured before spawn. The supplied
    /// pathname is never consulted for this decision.
    public static func validateDynamicExecutable(pid: pid_t,
                                                 expected: HostCodeSignatureTrust,
                                                 identity: HostExecutableCodeIdentity) throws {
        try validateDynamicRequirement(pid: pid, expected: expected, identity: identity)

        // The dynamic requirement above is the loaded-image authorization. The
        // following read is only an additional consistency check of the signing
        // class/team; it is not secure proof of the loaded image.
        let code = try dynamicCode(pid: pid)
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
              let staticCode else { throw HostCodeSignatureError.invalidSignature }
        let verified = try classify(staticCode, identifier: expected.identifier,
                                    kind: expected.kind,
                                    teamIdentifier: expected.teamIdentifier)
        guard verified.trust == expected,
              verified.codeDirectoryHash == identity.codeDirectoryHash else {
            throw HostCodeSignatureError.invalidSignature
        }
    }

    /// Applies only the dynamic requirement to the exclusively owned suspended
    /// child. This boundary is testable independently of later static-signing
    /// consistency reads.
    static func validateDynamicRequirement(pid: pid_t,
                                           expected: HostCodeSignatureTrust,
                                           identity: HostExecutableCodeIdentity) throws {
        guard identity.isWellFormed else { throw HostCodeSignatureError.invalidSignature }
        let code = try dynamicCode(pid: pid)
        let requirement = try dynamicRequirement(expected: expected, identity: identity)
        guard SecCodeCheckValidity(code, [], requirement) == errSecSuccess else {
            throw HostCodeSignatureError.invalidSignature
        }
    }

    /// The actual requirement applied to the suspended child. It conjoins the
    /// existing publisher/identifier policy with the exact canonical CDHash
    /// captured during static verification, so a same-identifier replacement
    /// cannot satisfy the dynamic check.
    static func dynamicRequirement(expected: HostCodeSignatureTrust,
                                   identity: HostExecutableCodeIdentity) throws -> SecRequirement {
        guard identity.isWellFormed else { throw HostCodeSignatureError.invalidSignature }
        let cdhash = "cdhash H\"\(identity.codeDirectoryHash)\""
        switch expected.kind {
        case .developerID:
            return try developerIDRequirement(identifier: expected.identifier,
                                              teamIdentifier: expected.teamIdentifier,
                                              cdhash: cdhash)
        case .adHoc:
            guard !expected.identifier.isEmpty else {
                throw HostCodeSignatureError.invalidSignature
            }
            return try requirement("identifier \(try quoted(expected.identifier)) and \(cdhash)")
        }
    }

    private static func dynamicCode(pid: pid_t) throws -> SecCode {
        var code: SecCode?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
              let code else { throw HostCodeSignatureError.invalidSignature }
        return code
    }

    static func peerIdentity(descriptor: Int32) throws -> HostPeerCodeIdentity {
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
              size == MemoryLayout<audit_token_t>.size else {
            throw HostCodeSignatureError.invalidSignature
        }
        let data = withUnsafeBytes(of: token) { Data($0) }
        var code: SecCode?
        let attributes = [kSecGuestAttributeAudit as String: data] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
              let code else { throw HostCodeSignatureError.invalidSignature }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
              let staticCode else { throw HostCodeSignatureError.invalidSignature }
        var path: CFURL?
        guard SecCodeCopyPath(staticCode, [], &path) == errSecSuccess,
              let path, (path as URL).path.hasPrefix("/") else {
            throw HostCodeSignatureError.invalidSignature
        }
        let verified = try classify(staticCode, identifier: nil, kind: nil, teamIdentifier: nil)
        return HostPeerCodeIdentity(
            trust: verified.trust, codeDirectoryHash: verified.codeDirectoryHash,
            executable: (path as URL).standardizedFileURL)
    }

    static func validatePeer(descriptor: Int32, expected: HostCodeSignatureTrust,
                             codeDirectoryHash: String) throws -> Bool {
        guard let code = try? peerCode(descriptor: descriptor) else { return false }
        let identity = HostExecutableCodeIdentity(architecture: .arm64,
                                                  codeDirectoryHash: codeDirectoryHash)
        let requirement = try dynamicRequirement(expected: expected, identity: identity)
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    static func codeIdentity(of bundle: URL,
                             expectation: HostCodeSignatureExpectation) throws -> HostPeerCodeIdentity {
        let verified = try verifiedCode(of: bundle, identifier: expectation.identifier,
                                         kind: expectation.kind,
                                         teamIdentifier: expectation.teamIdentifier)
        return HostPeerCodeIdentity(trust: verified.trust,
                                    codeDirectoryHash: verified.codeDirectoryHash,
                                    executable: bundle.standardizedFileURL)
    }

    /// A static signing read proposes an identity; only the requirement on
    /// the loaded code object authenticates it for LAN identity access.
    static func runningCodeIdentity() throws -> HostPeerCodeIdentity {
        var current: SecCode?
        var staticCode: SecStaticCode?
        var path: CFURL?
        guard SecCodeCopySelf([], &current) == errSecSuccess, let current,
              SecCodeCopyStaticCode(current, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopyPath(staticCode, [], &path) == errSecSuccess, let path else {
            throw HostCodeSignatureError.invalidSignature
        }
        let verified = try classify(staticCode, identifier: nil, kind: nil, teamIdentifier: nil)
        let exact = HostExecutableCodeIdentity(architecture: .arm64, codeDirectoryHash: verified.codeDirectoryHash)
        let requirement = try dynamicRequirement(expected: verified.trust, identity: exact)
        guard SecCodeCheckValidity(current, [], requirement) == errSecSuccess else {
            throw HostCodeSignatureError.invalidSignature
        }
        let codePath = (path as URL).standardizedFileURL
        guard let executable = Bundle.main.executableURL?.standardizedFileURL,
              codePath.path == executable.path || codePath.path == Bundle.main.bundleURL.standardizedFileURL.path else {
            throw HostCodeSignatureError.invalidSignature
        }
        return HostPeerCodeIdentity(trust: verified.trust, codeDirectoryHash: verified.codeDirectoryHash,
                                    executable: executable)
    }

    private static func peerCode(descriptor: Int32) throws -> SecCode {
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
              size == MemoryLayout<audit_token_t>.size else {
            throw HostCodeSignatureError.invalidSignature
        }
        let data = withUnsafeBytes(of: token) { Data($0) }
        var code: SecCode?
        let attributes = [kSecGuestAttributeAudit as String: data] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
              let code else { throw HostCodeSignatureError.invalidSignature }
        return code
    }

    private struct VerifiedCode {
        let trust: HostCodeSignatureTrust
        let codeDirectoryHash: String
    }

    private static func trust(of url: URL,
                              identifier: String?,
                              kind: HostCodeSignatureKind,
                              teamIdentifier: String?) throws -> HostCodeSignatureTrust {
        try verifiedCode(of: url, identifier: identifier, kind: kind,
                         teamIdentifier: teamIdentifier).trust
    }

    private static func verifiedCode(of url: URL,
                                     identifier: String?,
                                     kind: HostCodeSignatureKind,
                                     teamIdentifier: String?,
                                     architecture: HostExecutableArchitecture? = nil) throws -> VerifiedCode {
        var code: SecStaticCode?
        let createStatus: OSStatus
        if let architecture {
            let attributes = [kSecCodeAttributeArchitecture as String: architecture.rawValue]
            createStatus = SecStaticCodeCreateWithPathAndAttributes(
                url as CFURL, [], attributes as CFDictionary, &code)
        } else {
            createStatus = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        }
        guard createStatus == errSecSuccess, let code else {
            throw HostCodeSignatureError.invalidSignature
        }
        let flags = SecCSFlags(rawValue:
            kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)

        let requirement: SecRequirement?
        switch kind {
        case .developerID:
            requirement = try developerIDRequirement(identifier: identifier,
                                                      teamIdentifier: teamIdentifier)
        case .adHoc:
            requirement = try identifierRequirement(identifier)
        }
        guard SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else {
            throw HostCodeSignatureError.invalidSignature
        }
        return try classify(code, identifier: identifier, kind: kind,
                            teamIdentifier: teamIdentifier)
    }

    private static func classify(_ code: SecStaticCode,
                                 identifier: String?,
                                 kind: HostCodeSignatureKind?,
                                 teamIdentifier: String?) throws -> VerifiedCode {
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &information) == errSecSuccess,
              let dictionary = information as? [String: Any],
              let signedIdentifier = dictionary[kSecCodeInfoIdentifier as String] as? String,
              !signedIdentifier.isEmpty,
              let unique = dictionary[kSecCodeInfoUnique as String] as? Data,
              unique.count == 20 || unique.count == 32
        else { throw HostCodeSignatureError.invalidSignature }
        if let identifier, signedIdentifier != identifier {
            throw HostCodeSignatureError.invalidSignature
        }
        let signedTeam = dictionary[kSecCodeInfoTeamIdentifier as String] as? String
        let signatureFlags = (dictionary[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let isAdHoc = signatureFlags & adHocSignatureFlag != 0
        // Security's canonical CDHash is 20 bytes. A 32-byte SHA-256 value is
        // reduced to its first 20 bytes, which is what the `cdhash` requirement
        // fact matches. Unknown lengths fail closed.
        let codeDirectoryHash = unique.prefix(20)
            .map { String(format: "%02x", $0) }.joined()

        switch kind {
        case .adHoc:
            guard isAdHoc, signedTeam == nil || signedTeam?.isEmpty == true else {
                throw HostCodeSignatureError.invalidSignature
            }
            return VerifiedCode(
                trust: HostCodeSignatureTrust(kind: .adHoc, identifier: signedIdentifier,
                                              teamIdentifier: nil),
                codeDirectoryHash: codeDirectoryHash)
        case .developerID:
            guard !isAdHoc,
                  let signedTeam,
                  !signedTeam.isEmpty,
                  teamIdentifier == nil || signedTeam == teamIdentifier
            else { throw HostCodeSignatureError.invalidSignature }
            return VerifiedCode(
                trust: HostCodeSignatureTrust(kind: .developerID, identifier: signedIdentifier,
                                              teamIdentifier: signedTeam),
                codeDirectoryHash: codeDirectoryHash)
        case nil:
            // Peer inspection names the actual signing class; policy is applied
            // separately against the exact expected identity.
            if isAdHoc {
                guard signedTeam == nil || signedTeam?.isEmpty == true else {
                    throw HostCodeSignatureError.invalidSignature
                }
                return VerifiedCode(
                    trust: HostCodeSignatureTrust(kind: .adHoc, identifier: signedIdentifier,
                                                  teamIdentifier: nil),
                    codeDirectoryHash: codeDirectoryHash)
            }
            guard let signedTeam, !signedTeam.isEmpty else {
                throw HostCodeSignatureError.invalidSignature
            }
            return VerifiedCode(
                trust: HostCodeSignatureTrust(kind: .developerID, identifier: signedIdentifier,
                                              teamIdentifier: signedTeam),
                codeDirectoryHash: codeDirectoryHash)
        }
    }

    /// Reads only the Mach-O header/architecture table. The static code object
    /// used for the Host executable is created with an explicit arm64
    /// architecture attribute, so the captured CodeDirectory hash belongs to
    /// that arm64 slice; this check rejects non-arm64 or unreadable formats.
    private static func requireARM64Code(at url: URL) throws {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw HostCodeSignatureError.invalidSignature
        }
        defer { try? handle.close() }

        func read(_ count: Int) throws -> Data {
            guard let data = try? handle.read(upToCount: count), data.count == count else {
                throw HostCodeSignatureError.invalidSignature
            }
            return data
        }

        let header = try read(8)
        let magic = header.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).bigEndian
        }
        switch magic {
        case machMagic64LittleEndian:
            let cpuType = header.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian
            }
            guard cpuType == arm64CPUType else {
                throw HostCodeSignatureError.invalidSignature
            }
        case fatMagic, fatMagic64:
            let count = header.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self).bigEndian
            }
            guard count > 0, count <= 64 else { throw HostCodeSignatureError.invalidSignature }
            let entrySize = magic == fatMagic64 ? 32 : 20
            let entries = try read(Int(count) * entrySize)
            let hasARM64 = (0..<Int(count)).contains { index in
                entries.withUnsafeBytes {
                    $0.loadUnaligned(fromByteOffset: index * entrySize, as: UInt32.self).bigEndian
                } == arm64CPUType
            }
            guard hasARM64 else { throw HostCodeSignatureError.invalidSignature }
        default:
            throw HostCodeSignatureError.invalidSignature
        }
    }

    private static func identifierRequirement(_ identifier: String?) throws -> SecRequirement? {
        guard let identifier else { return nil }
        return try requirement("identifier \(try quoted(identifier))")
    }

    private static func developerIDRequirement(identifier: String?,
                                               teamIdentifier: String?,
                                               cdhash: String? = nil) throws -> SecRequirement {
        var clauses = ["anchor apple generic",
                       "certificate leaf[field.\(developerIDMarkerOID)] exists"]
        if let identifier {
            clauses.append("identifier \(try quoted(identifier))")
        }
        if let teamIdentifier {
            clauses.append("certificate leaf[subject.OU] = \(try quoted(teamIdentifier))")
        }
        if let cdhash {
            clauses.append(cdhash)
        }
        return try requirement(clauses.joined(separator: " and "))
    }

    private static func requirement(_ text: String) throws -> SecRequirement {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
              let requirement
        else { throw HostCodeSignatureError.invalidRequirement }
        return requirement
    }

    private static func quoted(_ value: String) throws -> String {
        // Requirement strings are built only from our validated identifiers and a
        // Team ID returned by Security. Reject quotes/backslashes defensively so a
        // future caller cannot inject requirement syntax.
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-")
        guard !value.isEmpty, value.unicodeScalars.allSatisfy(allowed.contains) else {
            throw HostCodeSignatureError.invalidRequirement
        }
        return "\"\(value)\""
    }
}
#endif

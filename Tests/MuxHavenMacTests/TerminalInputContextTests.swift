#if os(macOS)
import AppKit
import Testing
@testable import MuxHavenMac

@MainActor @Suite(.serialized)
struct TerminalInputContextTests {
    @Test func focusedRefreshUsesTheCurrentContextInsteadOfAnInactiveViewContext() async throws {
        let fixture = try await Fixture.ready()
        defer { fixture.close() }
        let current = ContextSpy(client: fixture.terminal)
        fixture.terminal.inputContexts.current = { current }
        fixture.post(NSApplication.didBecomeActiveNotification)
        await settle()
        #expect(current.events == [.invalidate])
        #expect(fixture.context.events.isEmpty)
    }

    @Test(arguments: [false, true])
    func absentOrForeignCurrentContextDoesNotFallBackToTheViewContext(_ hasForeignClient: Bool) async throws {
        let fixture = try await Fixture.ready()
        defer { fixture.close() }
        let field = NSTextView(frame: .zero)
        let foreign = ContextSpy(client: field)
        fixture.terminal.inputContexts.current = { hasForeignClient ? foreign : nil }
        fixture.post(NSApplication.didBecomeActiveNotification)
        await settle()
        #expect(fixture.context.events.isEmpty)
        #expect(foreign.events.isEmpty)
        #expect(foreign.client as AnyObject === field)
    }

    @Test func notificationDuringCurrentLookupDoesNotQueueAnotherRefresh() async throws {
        let fixture = try await Fixture.ready()
        defer { fixture.close() }
        var lookups = 0
        fixture.terminal.inputContexts.current = { [weak fixture] in
            lookups += 1
            fixture?.post(NSApplication.didBecomeActiveNotification)
            return fixture?.context
        }
        fixture.post(NSApplication.didBecomeActiveNotification)
        await settle()
        #expect(lookups == 1)
        #expect(fixture.context.events == [.invalidate])
    }

    @Test(arguments: ["key", "responder", "detach", "preedit", "roundTrip"])
    func stateChangedDuringCurrentLookupPreventsStaleInvalidation(_ change: String) async throws {
        let fixture = try await Fixture.ready()
        defer { fixture.close() }
        fixture.terminal.inputContexts.current = { [weak fixture] in
            guard let fixture else { return nil }
            switch change {
            case "key":
                fixture.window.reportsKey = false
                fixture.post(NSWindow.didResignKeyNotification)
            case "responder", "roundTrip":
                let field = NSTextView(frame: .zero)
                fixture.window.contentView?.addSubview(field)
                #expect(fixture.window.makeFirstResponder(field))
                if change == "roundTrip" {
                    #expect(fixture.window.makeFirstResponder(fixture.terminal))
                }
            case "detach": fixture.terminal.removeFromSuperview()
            default: fixture.beginPreedit()
            }
            return fixture.context
        }
        fixture.post(NSApplication.didBecomeActiveNotification)
        await settle()
        #expect(fixture.context.events.isEmpty)
        if change == "preedit" { #expect(fixture.terminal.hasMarkedText()) }
    }

    @Test func nativeFieldFocusLeavesActivationToAppKit() async throws {
        let fixture = try await Fixture.ready()
        defer { fixture.close() }
        let field = NSTextView(frame: .zero)
        fixture.window.contentView?.addSubview(field)
        #expect(fixture.window.makeFirstResponder(field))
        #expect(fixture.context.events.isEmpty)
    }

    @Test func initialWindowEntryAcquiresFocusAndRefreshesOnce() async throws {
        let fixture = Fixture()
        defer { fixture.close() }
        #expect(fixture.context.events.isEmpty)
        await settle()
        #expect(fixture.window.firstResponder === fixture.terminal)
        #expect(fixture.context.events == [.invalidate])
    }

    @Test func successfulFirstResponderRefreshesOnTheNextMainQueueTurn() async throws {
        let fixture = try await Fixture.ready()
        defer { fixture.close() }
        #expect(fixture.terminal.becomeFirstResponder())
        #expect(fixture.context.events.isEmpty)
        await settle()
        #expect(fixture.context.events == [.invalidate])
    }

    @Test(arguments: [NSWindow.didBecomeKeyNotification, NSApplication.didBecomeActiveNotification])
    func lifecycleNotificationOnlyInvalidatesCoordinates(_ name: Notification.Name) async throws {
        let fixture = try await Fixture.ready()
        defer { fixture.close() }
        fixture.post(name)
        #expect(fixture.context.events.isEmpty)
        await settle()
        #expect(fixture.context.events == [.invalidate])
    }

    @Test func duplicateAndReentrantNotificationsDoNotLoop() async throws {
        let fixture = try await Fixture.ready()
        defer { fixture.close() }
        fixture.context.onInvalidate = { [weak fixture] in
            fixture?.post(NSApplication.didBecomeActiveNotification)
        }
        #expect(fixture.terminal.becomeFirstResponder())
        fixture.post(NSWindow.didBecomeKeyNotification)
        fixture.post(NSApplication.didBecomeActiveNotification)
        await settle()
        #expect(fixture.context.events == [.invalidate])
    }

    @Test func preeditThatStartsBeforeRefreshIsPreserved() async throws {
        let fixture = try await Fixture.ready()
        defer { fixture.close() }
        fixture.post(NSApplication.didBecomeActiveNotification)
        fixture.beginPreedit()
        await settle()
        #expect(fixture.context.events.isEmpty)
        #expect(fixture.currentLookups == 0)
        #expect(fixture.terminal.hasMarkedText())
        #expect(fixture.terminal.subviews.compactMap { $0 as? NSTextView }.first?.string == "ni")
    }

    @Test func backgroundWindowIsNotReactivated() async throws {
        let fixture = try await Fixture.ready()
        defer { fixture.close() }
        fixture.window.reportsKey = false
        fixture.post(NSApplication.didBecomeActiveNotification)
        await settle()
        #expect(fixture.context.events.isEmpty)
        #expect(fixture.currentLookups == 0)
    }

    @Test func queuedRefreshDoesNotStealFocusFromANativeField() async throws {
        let fixture = try await Fixture.ready()
        defer { fixture.close() }
        fixture.post(NSWindow.didBecomeKeyNotification)
        let field = NSTextView(frame: .zero)
        fixture.window.contentView?.addSubview(field)
        #expect(fixture.window.makeFirstResponder(field))
        fixture.context.events = []
        await settle()
        #expect(fixture.context.events.isEmpty)
        #expect(fixture.currentLookups == 0)
        #expect(fixture.window.firstResponder === field)
    }

    @Test func notificationsFromOtherWindowsAreIgnored() async throws {
        let fixture = try await Fixture.ready()
        defer { fixture.close() }
        let other = Fixture.makeWindow()
        defer { other.close() }
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: other)
        await settle()
        #expect(fixture.context.events.isEmpty)
    }

    @Test func resignationDiscardsPreeditWithoutInvokingActivationCallbacks() async throws {
        let fixture = try await Fixture.ready()
        defer { fixture.close() }
        fixture.beginPreedit()
        #expect(fixture.terminal.resignFirstResponder())
        #expect(fixture.context.events == [.discard])
        #expect(fixture.currentLookups == 0)
        #expect(!fixture.terminal.hasMarkedText())
        #expect(fixture.terminal.subviews.compactMap { $0 as? NSTextView }.isEmpty)
    }

    @Test func resignationWithoutPreeditDoesNotDiscardText() async throws {
        let fixture = try await Fixture.ready()
        defer { fixture.close() }
        #expect(fixture.terminal.resignFirstResponder())
        #expect(fixture.context.events.isEmpty)
    }

    @Test func resignationAfterKeyLossStillDiscardsLocalPreedit() async throws {
        let fixture = try await Fixture.ready()
        defer { fixture.close() }
        fixture.beginPreedit()
        fixture.window.reportsKey = false
        fixture.post(NSWindow.didResignKeyNotification)
        let field = NSTextView(frame: .zero)
        fixture.window.contentView?.addSubview(field)
        #expect(fixture.window.makeFirstResponder(field))
        #expect(fixture.context.events == [.discard])
        #expect(!fixture.terminal.hasMarkedText())
    }

    @Test(arguments: ["key", "responder", "detach", "preedit"])
    func reentrantCoordinateInvalidationDoesNotInvokeActivationCallbacks(_ change: String) async throws {
        let fixture = try await Fixture.ready()
        defer { fixture.close() }
        fixture.context.onInvalidate = { [weak fixture] in
            guard let fixture else { return }
            fixture.context.onInvalidate = nil
            switch change {
            case "key":
                fixture.window.reportsKey = false
                fixture.post(NSWindow.didResignKeyNotification)
            case "responder":
                let field = NSTextView(frame: .zero)
                fixture.window.contentView?.addSubview(field)
                #expect(fixture.window.makeFirstResponder(field))
            case "detach": fixture.terminal.removeFromSuperview()
            default: fixture.beginPreedit()
            }
        }
        fixture.post(NSApplication.didBecomeActiveNotification)
        await settle()
        #expect(fixture.context.events == [.invalidate])
        if change == "preedit" { #expect(fixture.terminal.hasMarkedText()) }
    }

    @Test func nativeFieldRoundTripRefreshesTheTerminalWithoutTakingTheFieldsFocus() async throws {
        let fixture = try await Fixture.ready()
        defer { fixture.close() }
        let field = NSTextView(frame: .zero)
        fixture.window.contentView?.addSubview(field)
        #expect(fixture.window.makeFirstResponder(field))
        fixture.context.events = []
        await settle()
        #expect(fixture.context.events.isEmpty)
        #expect(fixture.window.firstResponder === field)
        #expect(fixture.window.makeFirstResponder(fixture.terminal))
        #expect(fixture.context.events.isEmpty)
        await settle()
        #expect(fixture.context.events == [.invalidate])
    }

    @Test func departureDiscardsPreeditAndCancelsQueuedRefresh() async throws {
        let fixture = try await Fixture.ready()
        defer { fixture.close() }
        fixture.post(NSApplication.didBecomeActiveNotification)
        fixture.beginPreedit()
        fixture.terminal.removeFromSuperview()
        await settle()
        #expect(fixture.context.events == [.discard])
        #expect(!fixture.terminal.hasMarkedText())
        #expect(fixture.terminal.window == nil)
    }

    @Test func obsoleteRefreshDoesNotSurviveAWindowMove() async throws {
        let fixture = try await Fixture.ready()
        defer { fixture.close() }
        let other = Fixture.makeWindow()
        defer { other.close() }
        fixture.post(NSWindow.didBecomeKeyNotification)
        fixture.terminal.removeFromSuperview()
        other.contentView?.addSubview(fixture.terminal)
        fixture.context.events = []
        await settle()
        #expect(fixture.context.events.isEmpty)
        #expect(other.firstResponder !== fixture.terminal)
    }

    @Test func missingContextStillClearsLocalPreeditOnResignation() async throws {
        let fixture = try await Fixture.ready()
        defer { fixture.close() }
        fixture.terminal.inputContexts.context = { _ in nil }
        fixture.beginPreedit()
        #expect(fixture.terminal.resignFirstResponder())
        #expect(!fixture.terminal.hasMarkedText())
        #expect(fixture.context.events.isEmpty)
    }

    @Test func losingKeyStatusCancelsQueuedRefreshWithoutDiscardingPreedit() async throws {
        let fixture = try await Fixture.ready()
        defer { fixture.close() }
        fixture.post(NSApplication.didBecomeActiveNotification)
        fixture.beginPreedit()
        fixture.window.reportsKey = false
        fixture.post(NSWindow.didResignKeyNotification)
        await settle()
        #expect(fixture.context.events.isEmpty)
        #expect(fixture.terminal.hasMarkedText())
    }
}

@MainActor
private func settle() async {
    for _ in 0..<3 {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

@MainActor
private final class Fixture {
    let window: KeyWindow
    let terminal: FocusTrackingTerminalView
    let context: ContextSpy
    var currentLookups = 0

    init() {
        _ = NSApplication.shared
        window = Self.makeWindow()
        terminal = FocusTrackingTerminalView(frame: NSRect(x: 0, y: 0, width: 480, height: 240))
        context = ContextSpy(client: terminal)
        terminal.inputContexts.context = { [context] _ in context }
        terminal.inputContexts.current = { [weak self] in
            self?.currentLookups += 1
            return self?.context
        }
        window.contentView?.addSubview(terminal)
    }

    static func makeWindow() -> KeyWindow {
        let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300),
                               styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    static func ready() async throws -> Fixture {
        let fixture = Fixture()
        #expect(fixture.window.makeFirstResponder(fixture.terminal))
        await settle()
        try #require(fixture.window.firstResponder === fixture.terminal)
        fixture.context.events = []
        fixture.currentLookups = 0
        return fixture
    }

    func post(_ name: Notification.Name) {
        NotificationCenter.default.post(name: name,
            object: name == NSApplication.didBecomeActiveNotification ? NSApp : window)
    }

    func beginPreedit() {
        terminal.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    func close() {
        window.reportsKey = false
        terminal.removeFromSuperview()
        window.close()
    }
}

@MainActor
private final class KeyWindow: NSWindow {
    var reportsKey = true
    override var isKeyWindow: Bool { reportsKey }
}

private final class ContextSpy: NSTextInputContext {
    enum Event { case activate, deactivate, discard, invalidate }
    var events: [Event] = []
    var onInvalidate: (@MainActor () -> Void)?
    // AppKit declares these Objective-C callbacks nonisolated. The view's
    // lifecycle is main-actor owned; fail immediately if that contract changes.
    override func activate() {
        MainActor.preconditionIsolated()
        events.append(.activate)
    }
    override func deactivate() {
        MainActor.preconditionIsolated()
        events.append(.deactivate)
    }
    override func discardMarkedText() {
        MainActor.preconditionIsolated()
        events.append(.discard)
    }
    override func invalidateCharacterCoordinates() {
        MainActor.preconditionIsolated()
        events.append(.invalidate)
        let callback = onInvalidate
        MainActor.assumeIsolated { callback?() }
    }
}
#endif

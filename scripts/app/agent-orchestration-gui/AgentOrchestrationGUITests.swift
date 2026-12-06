import XCTest

/// Actual MuxHaven GUI interaction for local agent orchestration.
///
/// The fixture never uses a real Claude or OpenCode account. The Host launches
/// the synthetic `claude` and `opencode` programs prepared by `guest-run.sh`,
/// and the synthetic main calls MuxHaven's real agent helper to create two
/// Host-owned children. This test only observes and drives the packaged app.
final class AgentOrchestrationGUITests: XCTestCase {
    private struct FixtureConfiguration: Decodable {
        let appPath: String
        let bundleIdentifier: String
        let prelaunched: Bool
        let stateDirectory: String
        let homeDirectory: String
        let binDirectory: String
        let fixtureRoot: String
    }

    /// Scheme and xcodebuild environment do not reliably cross the UI-test
    /// runner boundary. A fixed, caller-created configuration file does.
    private static let configurationURL = URL(fileURLWithPath: "/tmp/muxhaven-agent-orchestration-gui/config.json")

    private var app: XCUIApplication!
    private var configuration: FixtureConfiguration!
    private var adoptionTrace: [String] = []

    override func setUpWithError() throws {
        continueAfterFailure = false
        executionTimeAllowance = 240
        let data = try Data(contentsOf: Self.configurationURL)
        configuration = try JSONDecoder().decode(FixtureConfiguration.self, from: data)

        let appURL = URL(fileURLWithPath: configuration.appPath).standardizedFileURL
        guard FileManager.default.isExecutableFile(atPath: appURL.path) else {
            XCTFail("Packaged app executable is missing: \(appURL.path)")
            return
        }
        if configuration.prelaunched {
            app = XCUIApplication(bundleIdentifier: configuration.bundleIdentifier)
        } else {
            app = XCUIApplication(url: appURL)
            app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        }
        app.launchEnvironment = [
            "HOME": configuration.homeDirectory,
            "CFFIXED_USER_HOME": configuration.homeDirectory,
            // HostServicePaths uses the app's temporary directory as a companion
            // socket base. Keep it short enough for sockaddr_un.sun_path.
            "TMPDIR": "/tmp",
            "PATH": configuration.binDirectory + ":/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
            "MUXHAVEN_GUI_STATE": configuration.stateDirectory,
            "MUXHAVEN_GUI_ROOT": configuration.fixtureRoot,
            "FAKE_MODE": "wire",
            "FAKE_VERSION": "2.2.7",
            "FAKE_EVENTS": configuration.stateDirectory + "/opencode-events.log",
            "FAKE_STAGES": configuration.stateDirectory + "/opencode-stages.log",
            "FAKE_COMMENT_INTERVAL": "1",
        ]
    }

    override func tearDownWithError() throws {
        if let app, app.state != .notRunning {
            app.terminate()
        }
    }

    @MainActor
    func testMainTwoChildrenCardDrillAndReturnControl() throws {
        XCTAssertNotNil(app)
        if configuration.prelaunched {
            app.activate()
        } else {
            app.launch()
        }
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30),
                      "MuxHaven did not reach the foreground. \(stateSummary())")

        adoptLegacyHostIfNeeded()
        let newMain = startMainSession()
        newMain.click()

        let panel = app.descendants(matching: .any)["agent-family-panel"]
        XCTAssertTrue(panel.waitForExistence(timeout: 120),
                      "The agent family panel did not appear after New Main Session. \(stateSummary())")
        XCTAssertTrue(waitForChildCards(panel, count: 2, timeout: 60),
                      "Expected two concurrent child cards. \(stateSummary())")

        let cards = panel.descendants(matching: .button)
        let firstLabel = cards.element(boundBy: 0).label
        let secondLabel = cards.element(boundBy: 1).label
        XCTAssertFalse(firstLabel.isEmpty, "First child card has no accessibility label")
        XCTAssertFalse(secondLabel.isEmpty, "Second child card has no accessibility label")

        XCTAssertTrue(helperSpawnSucceeded("alpha"), "The alpha helper spawn did not succeed. \(stateSummary())")
        XCTAssertTrue(helperSpawnSucceeded("beta"), "The beta helper spawn did not succeed. \(stateSummary())")
        XCTAssertTrue(helperChildIDsDiffer(), "The two helper spawns did not return distinct child IDs. \(stateSummary())")
        XCTAssertTrue(mainReceivedAgentEnvironment(), "The main terminal did not receive the agent environment. \(stateSummary())")

        // First card: drill into the child terminal, then return control to the main.
        cards.element(boundBy: 0).tap()
        let returnToMain = app.buttons["agent-return-to-main"]
        XCTAssertTrue(returnToMain.waitForExistence(timeout: 30),
                      "Opening the first child did not expose Return to Main. \(stateSummary())")
        XCTAssertFalse(panel.exists, "The main-only child panel remained visible on the child page")
        returnToMain.tap()
        XCTAssertTrue(panel.waitForExistence(timeout: 30),
                      "Return to Main did not restore the main session. \(stateSummary())")
        XCTAssertFalse(returnToMain.exists, "Return to Main remained on the main session page")

        // Second card: the same round trip must work for the sibling child.
        XCTAssertTrue(waitForChildCards(panel, count: 2, timeout: 30),
                      "The child cards did not reappear after returning. \(stateSummary())")
        cards.element(boundBy: 1).tap()
        XCTAssertTrue(returnToMain.waitForExistence(timeout: 30),
                      "Opening the second child did not expose Return to Main. \(stateSummary())")
        returnToMain.tap()
        XCTAssertTrue(panel.waitForExistence(timeout: 30),
                      "The second Return to Main did not restore the main session. \(stateSummary())")
        XCTAssertTrue(waitForChildCards(panel, count: 2, timeout: 30),
                      "Both children should remain after returning control. \(stateSummary())")

        // A further return is idempotent from the UI: the main has no child toolbar action.
        XCTAssertFalse(returnToMain.exists, "Return to Main should not be present on the main session")

    }

    @MainActor
    private func adoptLegacyHostIfNeeded() {
        // A fresh isolated install starts on the legacy Host, which does not
        // expose agent orchestration. Adopt it through the real Settings UI;
        // an already-managed install simply has no adoption button.
        adoptionTrace.append("start")
        app.typeKey(",", modifierFlags: .command)
        let adopt = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Adopt Legacy Host")).firstMatch
        let continueAdoption = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Continue Legacy Host Adoption")).firstMatch
        let adopted = app.staticTexts["Legacy Host adopted"]
        if !adopt.waitForExistence(timeout: 2) && !continueAdoption.waitForExistence(timeout: 1) {
            adoptionTrace.append("settings-button-missing; menu-fallback")
            app.menuBars.menuBarItems["MuxHaven"].click()
            let settings = app.menuItems.matching(NSPredicate(format: "label CONTAINS %@", "Settings")).firstMatch
            if settings.waitForExistence(timeout: 2) { settings.click() }
        }
        adoptionTrace.append("adopt=\(adopt.exists) continue=\(continueAdoption.exists) adopted=\(adopted.exists) scroll=\(app.scrollViews.count)")
        if adopt.waitForExistence(timeout: 5) || continueAdoption.waitForExistence(timeout: 1) {
            let button = adopt.exists ? adopt : continueAdoption
            adoptionTrace.append("buttonHittable=\(button.isHittable)")
            if !button.isHittable, app.scrollViews.firstMatch.exists {
                app.scrollViews.firstMatch.swipeUp()
                adoptionTrace.append("swiped; hittable=\(button.isHittable)")
            }
            if button.isHittable {
                button.tap()
                adoptionTrace.append("tapped")
            } else {
                adoptionTrace.append("button-not-hittable")
            }
            let deadline = Date(timeIntervalSinceNow: 90)
            while Date() < deadline {
                if adopted.exists { adoptionTrace.append("adopted"); break }
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.5))
            }
        }
        app.typeKey("w", modifierFlags: .command)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 1))
    }

    @MainActor
    private func startMainSession() -> XCUIElement {
        let fileMenu = app.menuBars.menuBarItems["File"]
        XCTAssertTrue(fileMenu.waitForExistence(timeout: 30),
                      "The application File menu is missing. \(stateSummary())")
        let item = app.menuItems["New Main Session"]
        for _ in 0..<60 {
            fileMenu.click()
            if item.waitForExistence(timeout: 1), item.isHittable {
                return item
            }
            app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.25))
        }
        XCTFail("New Main Session is absent: the running Host did not negotiate agent orchestration revision 1. \(stateSummary())")
        return item
    }

    @MainActor
    private func waitForChildCards(_ panel: XCUIElement, count: Int, timeout: TimeInterval) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        repeat {
            if panel.descendants(matching: .button).count >= count { return true }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.25))
        } while Date() < deadline
        return panel.descendants(matching: .button).count >= count
    }

    private func helperChildIDsDiffer() -> Bool {
        guard let alpha = stateValue("spawn-alpha.json")?["child"] as? String,
              let beta = stateValue("spawn-beta.json")?["child"] as? String else {
            return false
        }
        return !alpha.isEmpty && !beta.isEmpty && alpha != beta
    }

    private func helperSpawnSucceeded(_ name: String) -> Bool {
        guard let value = stateValue("spawn-\(name).json"),
              value["status"] as? Int == 0,
              let child = value["child"] as? String,
              !child.isEmpty else { return false }
        return true
    }

    private func mainReceivedAgentEnvironment() -> Bool {
        guard let value = stateValue("main.environment.json") else { return false }
        return value["hasCredential"] as? Bool == true
            && value["hasSocket"] as? Bool == true
            && value["hasAgent"] as? Bool == true
            && value["hasAppendSystemPrompt"] as? Bool == true
    }

    private func stateValue(_ name: String) -> [String: Any]? {
        let url = URL(fileURLWithPath: configuration.stateDirectory).appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    private func stateSummary() -> String {
        let directory = URL(fileURLWithPath: configuration.stateDirectory)
        let names = ["main.environment.json", "spawn-alpha.json", "spawn-beta.json", "main.spawn-failed.txt"]
        var lines: [String] = []
        for name in names {
            let url = directory.appendingPathComponent(name)
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                lines.append("\(name): \(text.prefix(2_000))")
            } else {
                lines.append("\(name): missing")
            }
        }
        let childrenDirectory = directory.appendingPathComponent("children")
        let children = (try? FileManager.default.contentsOfDirectory(
            at: childrenDirectory, includingPropertiesForKeys: nil)) ?? []
        let markers = children.filter { $0.pathExtension == "json" }.compactMap { url -> String? in
            guard let data = try? Data(contentsOf: url),
                  let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            return value["harness"] as? String
        }
        lines.append("live child markers: \(markers.count) harnesses=\(markers.sorted())")
        lines.append("adoption: \(adoptionTrace.joined(separator: " | "))")
        return lines.joined(separator: "\n")
    }
}

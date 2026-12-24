import XCTest

final class PartyBox_ControllerUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testHostPickerCompatibilityAndNamePersistence() throws {
        let suite = "PartyBoxControllerUITests.\(UUID().uuidString)"
        var app = launch(scenario: "populated-picker", additional: [
            "--defaults-suite", suite,
            "--controller-id", "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE",
            "--display-name", "Initial",
        ])
        let compatible = element("controller.host.127.0.0.1:49999", in: app)
        let incompatible = element("controller.host.127.0.0.1:49998", in: app)
        XCTAssertTrue(compatible.waitForExistence(timeout: 5))
        XCTAssertTrue(compatible.isEnabled)
        XCTAssertTrue(incompatible.exists)
        XCTAssertFalse(incompatible.isEnabled)

        let name = element("controller.name.field", in: app)
        replaceText(in: name, with: "Ada Lovelace")
        let save = element("controller.name.save", in: app)
        save.tap()
        let saved = NSPredicate(format: "value == %@", "Saved Ada Lovelace")
        expectation(for: saved, evaluatedWith: save)
        waitForExpectations(timeout: 3)
        app.terminate()

        app = launch(scenario: "empty-picker", additional: ["--defaults-suite", suite])
        let relaunchedName = element("controller.name.field", in: app)
        XCTAssertEqual(relaunchedName.value as? String, "Ada Lovelace")
        replaceText(in: relaunchedName, with: "Grace Hopper")
        relaunchedName.typeText(XCUIKeyboardKey.return.rawValue)
        let submitted = NSPredicate(format: "value == %@", "Saved Grace Hopper")
        expectation(for: submitted, evaluatedWith: element("controller.name.save", in: app))
        waitForExpectations(timeout: 3)
    }

    @MainActor
    func testLobbyLayout() { assertLayout("lobby", identifier: "controller.layout.lobby") }
    @MainActor func testMenuLayout() { assertLayout("menu", identifier: "controller.layout.menu") }
    @MainActor func testPaddleBottomLayout() { assertLayout("paddle-bottom", identifier: "controller.layout.paddle.bottom") }
    @MainActor func testPaddleTopLayout() { assertLayout("paddle-top", identifier: "controller.layout.paddle.top") }
    @MainActor func testPaddleLeftLayout() { assertLayout("paddle-left", identifier: "controller.layout.paddle.left") }
    @MainActor func testPaddleRightLayout() { assertLayout("paddle-right", identifier: "controller.layout.paddle.right") }
    @MainActor func testPongBenchLayout() { assertLayout("pong-bench", identifier: "controller.layout.pong.bench") }
    @MainActor func testSnakePitLayout() { assertLayout("snake-pit", identifier: "controller.layout.snake-pit") }
    @MainActor func testSnakePitArrowsLayout() { assertLayout("snake-pit-arrows", identifier: "controller.layout.snake-pit") }
    @MainActor func testLastLightLayout() { assertLayout("last-light", identifier: "controller.layout.last-light") }
    @MainActor func testBumperBrawlLayout() { assertLayout("bumper-brawl", identifier: "controller.layout.bumper-brawl") }
    @MainActor func testPaintRushLayout() { assertLayout("paint-rush", identifier: "controller.layout.paint-rush") }
    @MainActor func testSkyHopLayout() { assertLayout("sky-hop", identifier: "controller.layout.sky-hop") }
    @MainActor func testHotFuseLayout() { assertLayout("hot-fuse", identifier: "controller.layout.hot-fuse") }
    @MainActor func testCashChaseLayout() { assertLayout("cash-chase", identifier: "controller.layout.cash-chase") }
    @MainActor func testSpectatorLayout() { assertLayout("spectator", identifier: "controller.layout.spectator") }
    @MainActor func testSavingResultsHidesReadiness() {
        assertLayout("saving-results-member", identifier: "controller.layout.gameOver")
    }

    @MainActor func testGameOverLayout() { assertLayout("game-over", identifier: "controller.layout.gameOver") }
    @MainActor func testHistoryLayout() { assertLayout("history", identifier: "controller.layout.history") }
    @MainActor func testConnectingLayout() { assertLayout("connecting", identifier: "controller.state.connecting") }
    @MainActor func testReconnectingLayout() { assertLayout("reconnecting", identifier: "controller.state.reconnecting") }
    @MainActor func testFullRejectionLayout() { assertLayout("full-rejection", identifier: "controller.state.rejected") }
    @MainActor func testVersionRejectionLayout() { assertLayout("version-rejection", identifier: "controller.state.rejected") }
    @MainActor func testConnectionLossLayout() { assertLayout("connection-loss", identifier: "controller.state.disconnected") }
    @MainActor func testLocalNetworkDenialLayout() { assertLayout("local-network-denial", identifier: "controller.discovery.help") }

    @MainActor
    func testCupHistoryShowsCoChampionTitle() {
        let app = launch(scenario: "cup-history")
        defer { app.terminate() }
        XCTAssertTrue(app.staticTexts["PARTY CUP CO-CHAMPION"].waitForExistence(timeout: 5))
        XCTAssertTrue(element("controller.history.cup.award", in: app).exists)
    }

    @MainActor
    func testCupHistoryShowsValidatedResultsWithoutAwards() {
        let app = launch(scenario: "cup-results")
        defer { app.terminate() }
        XCTAssertTrue(app.staticTexts["PARTY CUP — RESULT UNAVAILABLE"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["PARTY CUP — #4"].exists)
        XCTAssertFalse(element("controller.history.cup.award", in: app).exists)
    }

    @MainActor
    private func assertLayout(_ scenario: String, identifier: String) {
        let app = launch(scenario: scenario)
        defer { app.terminate() }
        XCTAssertTrue(element(identifier, in: app).waitForExistence(timeout: 5), "Missing fixture \(scenario)")
        switch scenario {
        case "spectator":
            XCTAssertEqual(element("controller.spectator.position", in: app).label, "#2 IN QUEUE")
        case "pong-bench":
            XCTAssertEqual(element("pong.bench.position", in: app).label, "ON DECK  #1")
        case "snake-pit-arrows":
            for direction in ["up", "down", "left", "right"] {
                XCTAssertTrue(element("snake.direction.\(direction)", in: app).exists)
            }
        case "snake-pit":
            XCTAssertTrue(element("snake.direction.swipe", in: app).exists)
            for turn in ["up", "down", "left", "right"] {
                XCTAssertTrue(app.buttons["snake.direction.swipe.\(turn)"].exists)
            }
            XCTAssertFalse(element("snake.direction.up", in: app).exists)
            for turn in ["up", "left", "down", "right"] {
                app.buttons["snake.direction.swipe.\(turn)"].tap()
                XCTAssertEqual(element("snake.direction.swipe", in: app).value as? String, turn)
            }
            app.typeKey(.leftArrow, modifierFlags: [])
            XCTAssertEqual(element("snake.direction.swipe", in: app).value as? String, "left")
        case "last-light":
            XCTAssertTrue(element("light.steer", in: app).exists)
        case "bumper-brawl":
            XCTAssertTrue(element("bumper.steer", in: app).exists)
            XCTAssertTrue(element("bumper.dash", in: app).exists)
        case "paint-rush":
            XCTAssertTrue(element("paint.steer", in: app).exists)
        case "sky-hop":
            XCTAssertTrue(element("sky.flap", in: app).exists)
            XCTAssertFalse(element("controller.touchStyle.toggle", in: app).exists)
        case "hot-fuse":
            XCTAssertTrue(element("fuse.steer", in: app).exists)
        case "cash-chase":
            XCTAssertTrue(element("chase.steer", in: app).exists)
        case "saving-results-member":
            XCTAssertTrue(app.staticTexts["WAITING FOR CAPTAIN"].exists)
            XCTAssertFalse(app.staticTexts["READY 1/2"].exists)
            XCTAssertFalse(element("controller.gameOver.next", in: app).exists)
        case "game-over":
            XCTAssertTrue(element("controller.gameOver.next", in: app).exists)
            XCTAssertTrue(element("controller.gameOver.menu", in: app).exists)
        default:
            break
        }
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Controller-\(scenario)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    func testPlayMenuAndDashAtLargestAccessibilityTextSize() {
        let app = launch(scenario: "bumper-brawl", additional: [
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ])
        defer { app.terminate() }
        let dash = element("bumper.dash", in: app)
        XCTAssertTrue(dash.waitForExistence(timeout: 5))
        XCTAssertFalse(element("controller.settings.open", in: app).exists)
        XCTAssertTrue(app.buttons["bumper.dash"].exists)
        XCTAssertEqual(dash.value as? String, "0")
        app.twoFingerTap()
        expectation(for: NSPredicate(format: "value == %@", "1"), evaluatedWith: dash)
        waitForExpectations(timeout: 2)
        app.typeKey(" ", modifierFlags: [])
        expectation(for: NSPredicate(format: "value == %@", "2"), evaluatedWith: dash)
        waitForExpectations(timeout: 2)
        let menu = element("controller.play.menu", in: app)
        XCTAssertTrue(menu.isHittable)
        menu.tap()
        XCTAssertTrue(element("controller.settings.disconnect", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(element("controller.settings.touchStyle", in: app).exists)
    }

    @MainActor
    func testChangingTurnsKeepsSettingsOpen() {
        let app = launch(scenario: "snake-pit")
        defer { app.terminate() }
        let menu = element("controller.play.menu", in: app)
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        menu.tap()
        let turns = element("controller.settings.snakeTurns", in: app)
        XCTAssertTrue(turns.waitForExistence(timeout: 3))
        turns.tap()
        app.buttons["Arrows"].tap()
        XCTAssertTrue(app.buttons["DONE"].isHittable)
        app.buttons["DONE"].tap()
        XCTAssertTrue(element("snake.direction.up", in: app).waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["DONE"].exists)
    }

    @MainActor
    func testFlapAnywhere() {
        let app = launch(scenario: "sky-hop")
        defer { app.terminate() }
        let flap = element("sky.flap", in: app)
        XCTAssertTrue(flap.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["sky.flap"].exists)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.22)).tap()
        expectation(for: NSPredicate(format: "value == %@", "1"), evaluatedWith: flap)
        waitForExpectations(timeout: 2)
        app.typeKey(" ", modifierFlags: [])
        expectation(for: NSPredicate(format: "value == %@", "2"), evaluatedWith: flap)
        waitForExpectations(timeout: 2)
    }

    @MainActor
    func testPaddleEndpointsUpdateLocalValueImmediately() throws {
        let app = launch(scenario: "paddle-left")
        let track = element("controller.paddle.track", in: app)
        XCTAssertTrue(track.waitForExistence(timeout: 5))
        track.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: track.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)))
        XCTAssertNotEqual(track.value as? String, "0.000")

        track.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: track.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5)))
        XCTAssertTrue((track.value as? String)?.hasPrefix("-") == true)
    }

    @MainActor
    func testThumbStickReturnsToNeutralWhilePositionPadsStayPut() throws {
        for (scenario, identifier, recenters) in [("paint-rush", "paint.steer", true), ("last-light", "light.steer", false)] {
            let app = launch(scenario: scenario)
            defer { app.terminate() }
            let pad = element(identifier, in: app)
            XCTAssertTrue(pad.waitForExistence(timeout: 5))
            let center = app.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.15))
            center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 80, dy: 0)))
            let value = try XCTUnwrap(pad.value as? String)
            if recenters {
                XCTAssertTrue(element("controller.steering.observed", in: app).waitForExistence(timeout: 2))
                XCTAssertEqual(value, "0.000, 0.000")
            } else {
                let axes = value.components(separatedBy: ", ").compactMap { Float($0) }
                XCTAssertEqual(axes.count, 2)
                XCTAssertTrue(axes.contains { abs($0) > 0.01 })
            }
        }
    }

    @MainActor
    func testCaptainLobbyBotAndMarkControls() {
        let app = launch(scenario: "lobby")
        defer { app.terminate() }
        XCTAssertTrue(element("controller.layout.lobby", in: app).waitForExistence(timeout: 5))
        for mark in ["circle", "square", "triangle", "diamond", "star", "hexagon", "plus", "ring"] {
            XCTAssertTrue(element("controller.mark.\(mark)", in: app).exists, "Missing mark \(mark)")
        }
        app.swipeUp()
        XCTAssertTrue(element("controller.lobby.bots.decrease", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(element("controller.lobby.bots.decrease", in: app).isEnabled)
        XCTAssertTrue(element("controller.lobby.bots.increase", in: app).isEnabled)
        XCTAssertEqual(element("controller.lobby.botDifficulty", in: app).label, "DIFFICULTY  HARD")
        XCTAssertTrue(element("controller.lobby.openMenu", in: app).exists)
    }

    @MainActor
    func testMemberLobbyRestrictsBotControls() {
        let app = launch(scenario: "lobby-member")
        defer { app.terminate() }
        XCTAssertTrue(element("controller.layout.lobby", in: app).waitForExistence(timeout: 5))
        app.swipeUp()
        XCTAssertTrue(element("controller.lobby.bots.decrease", in: app).waitForExistence(timeout: 3))
        XCTAssertFalse(element("controller.lobby.bots.decrease", in: app).isEnabled)
        XCTAssertFalse(element("controller.lobby.bots.increase", in: app).isEnabled)
        XCTAssertFalse(element("controller.lobby.openMenu", in: app).exists)
    }

    @MainActor
    func testCaptainMenuControls() {
        let app = launch(scenario: "menu")
        defer { app.terminate() }
        XCTAssertTrue(element("controller.menu.select", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(element("controller.menu.back", in: app).exists)
        XCTAssertFalse(element("controller.menu.ready", in: app).exists)
    }

    @MainActor
    func testMemberMenuReadyControl() {
        let app = launch(scenario: "menu-member")
        defer { app.terminate() }
        let ready = element("controller.menu.ready", in: app)
        XCTAssertTrue(ready.waitForExistence(timeout: 5))
        XCTAssertEqual(ready.label, "CANCEL READY")
        XCTAssertFalse(element("controller.menu.select", in: app).exists)
        XCTAssertFalse(element("controller.menu.back", in: app).exists)
    }

    @MainActor
    func testMemberGameOverControls() {
        let app = launch(scenario: "game-over-member")
        defer { app.terminate() }
        let next = element("controller.gameOver.next", in: app)
        XCTAssertTrue(next.waitForExistence(timeout: 5))
        XCTAssertEqual(next.label, "CANCEL READY")
        XCTAssertTrue(element("controller.gameOver.botDifficulty", in: app).exists)
        XCTAssertFalse(element("controller.gameOver.menu", in: app).exists)
    }

    @MainActor
    func testConnectionErrorRecoversToPicker() throws {
        let app = launch(scenario: "connection-loss")
        let back = element("controller.error.back", in: app)
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(element("controller.hostPicker", in: app).waitForExistence(timeout: 5))
    }

    @MainActor
    func testDiagnosticsExportFailureShowsLocalizedReason() throws {
        // A cold simulator can spend a minute each attaching accessibility and acknowledging a tap.
        executionTimeAllowance = 180
        let app = launch(scenario: "history", additional: ["--fail-diagnostics-export"])
        defer { app.terminate() }
        let prepareID = "controller.history.diagnostics.prepare"
        let prepare = app.buttons[prepareID]
        let history = app.scrollViews.containing(.button, identifier: prepareID).firstMatch
        XCTAssertTrue(prepare.waitForExistence(timeout: 5))
        for _ in 0..<5 {
            if prepare.isHittable { break }
            history.swipeUp()
        }
        XCTAssertTrue(prepare.isHittable)
        prepare.tap()

        let failure = element("controller.history.diagnostics.error", in: app)
        XCTAssertTrue(failure.waitForExistence(timeout: 5))
        let failureText = [failure.label, failure.value as? String ?? ""].joined(separator: " ")
        XCTAssertTrue(
            failureText.contains("Diagnostics couldn’t be prepared:")
                && failureText.localizedCaseInsensitiveContains("permission"),
            "Unexpected diagnostics error: \(failureText)"
        )
    }

    @MainActor
    func testLiveConnectionThroughFaultRig() throws {
        guard let address = ProcessInfo.processInfo.environment["PARTYBOX_FAULT_HOST"],
              !address.isEmpty,
              address != "$(PARTYBOX_FAULT_HOST)" else {
            throw XCTSkip("scripts/verify.sh supplies PARTYBOX_FAULT_HOST for the live smoke flow")
        }
        let suite = "PartyBoxControllerUITests.Live.\(UUID().uuidString)"
        let arguments = [
            "--host", address,
            "--defaults-suite", suite,
            "--controller-id", "BBBBBBBB-CCCC-DDDD-EEEE-FFFFFFFFFFFF",
        ]
        var app = launch(additional: arguments)
        addUIInterruptionMonitor(withDescription: "Local Network") { alert in
            for title in ["Allow", "OK"] where alert.buttons[title].exists {
                alert.buttons[title].tap()
                return true
            }
            return false
        }
        app.staticTexts["PARTYBOX"].tap()
        let name = app.textFields["controller.name.field"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        XCTAssertEqual(name.placeholderValue, "Player")
        name.tap()
        name.typeText("Live Tester")
        join(address, in: app, expectingName: "Live Tester")
        app.terminate()

        app = launch(additional: arguments)
        let savedName = app.textFields["controller.name.field"]
        XCTAssertTrue(savedName.waitForExistence(timeout: 5))
        XCTAssertEqual(savedName.value as? String, "Live Tester")
        replaceText(in: savedName, with: " ")
        join(address, in: app, expectingName: "Player")
    }

    @MainActor
    private func join(_ address: String, in app: XCUIApplication, expectingName name: String) {
        let host = element("controller.host.\(address)", in: app)
        XCTAssertTrue(host.waitForExistence(timeout: 5))
        if !host.isHittable { app.swipeUp() }
        host.tap()
        XCTAssertTrue(element("controller.state.connected", in: app).waitForExistence(timeout: 8))
        XCTAssertTrue(element("controller.layout.lobby", in: app).waitForExistence(timeout: 8))
        let player = element("controller.player.label", in: app).label
        XCTAssertTrue(player.contains(" P") && player.hasSuffix(name), "Unexpected player label: \(player)")
    }

    @MainActor
    private func launch(scenario: String? = nil, additional: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--disable-animations", "--disable-effects", "--seed", "42"]
        if let scenario { app.launchArguments += ["--scenario", scenario] }
        app.launchArguments += additional
        app.launch()
        return app
    }

    @MainActor
    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    @MainActor
    private func replaceText(in element: XCUIElement, with value: String) {
        element.tap()
        let current = (element.value as? String)?.count ?? 24
        element.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current))
        element.typeText(value)
    }
}

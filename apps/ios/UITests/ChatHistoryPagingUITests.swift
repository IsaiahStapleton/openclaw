import XCTest

/// Fork-only proof for PR #216302 (first-page history cap), run on a GitHub
/// macOS runner against the seeded proof gateway started by
/// scripts/fork-ios-history-proof-gateway.mts. Requires:
///   TEST_RUNNER_OPENCLAW_IOS_HISTORY_PROOF=1
///   TEST_RUNNER_OPENCLAW_IOS_LIVE_SETUP_CODE={"url":"ws://127.0.0.1:19895","token":...}
/// The gateway-side request log (params + response wire sizes) is captured by
/// the proxy in that script; this test proves the app behavior end to end:
/// the bounded first page renders, older pages load on scroll-up, and the
/// reading position survives the older-page insertion.
@MainActor
final class ChatHistoryPagingUITests: XCTestCase {
    private static let sessionKey = "agent:main:ios-history-proof"
    private static let newestIndex = 799
    /// The capped first page ends at M719 for this seed, so any row at or below this index can only
    /// have come from an older page.
    private static let olderPageIndex = 700

    private struct ProofRow {
        let index: Int
        let frame: CGRect
    }

    private func capture(_ name: String, in app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        self.add(attachment)
    }

    /// Reads every on-screen proof row from one accessibility snapshot, top to bottom.
    private func visibleRows(in transcript: XCUIElement) -> [ProofRow] {
        guard let root = try? transcript.snapshot() else { return [] }
        let viewport = root.frame
        var rows: [Int: CGRect] = [:]
        func visit(_ node: any XCUIElementSnapshot) {
            if let marker = node.label.range(of: "HISTORY-PROOF-M"),
               let index = Int(node.label[marker.upperBound...].prefix(3)),
               node.frame.intersects(viewport),
               rows[index] == nil
            {
                rows[index] = node.frame
            }
            for child in node.children {
                visit(child)
            }
        }
        visit(root)
        return rows.map { ProofRow(index: $0.key, frame: $0.value) }.sorted { $0.index < $1.index }
    }

    private func waitForRow(
        in transcript: XCUIElement,
        timeout: TimeInterval,
        where matches: (ProofRow) -> Bool) -> Bool
    {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if self.visibleRows(in: transcript).contains(where: matches) { return true }
            sleep(1)
        } while Date() < deadline
        return false
    }

    private func allowLocalNetworkIfAsked(timeout: TimeInterval) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.alerts.firstMatch.buttons["Allow"]
        if allow.waitForExistence(timeout: timeout) {
            allow.tap()
        }
    }

    private func connect(_ app: XCUIApplication, setupCode: String) {
        XCTAssertTrue(app.buttons["Continue"].waitForExistence(timeout: 60))
        app.buttons["Continue"].tap()
        self.allowLocalNetworkIfAsked(timeout: 8)
        XCTAssertTrue(app.buttons["Connect Manually"].waitForExistence(timeout: 30))
        app.buttons["Connect Manually"].tap()
        let setup = app.textFields["Enter setup code"]
        XCTAssertTrue(setup.waitForExistence(timeout: 30))
        setup.tap()
        setup.typeText(setupCode)
        app.buttons["Apply"].tap()

        // Apply only stages the link: the app shows the endpoint and waits for an explicit Connect.
        // The chat behind the wizard has its own Connect button, so pick the one that can be tapped.
        XCTAssertTrue(app.buttons["Use Manual Setup"].waitForExistence(timeout: 60), app.debugDescription)
        var staged: XCUIElement?
        for _ in 0..<6 where staged == nil {
            staged = app.buttons.matching(NSPredicate(format: "label == %@", "Connect"))
                .allElementsBoundByIndex.last(where: { $0.isHittable })
            if staged == nil { app.swipeUp() }
        }
        guard let staged else { return XCTFail("no tappable Connect button: \(app.debugDescription)") }
        self.capture("history-setup-link-staged", in: app)
        staged.tap()

        let connected = app.staticTexts["You're connected"]
        let deadline = Date().addingTimeInterval(180)
        while !connected.exists, Date() < deadline {
            self.allowLocalNetworkIfAsked(timeout: 3)
        }
        XCTAssertTrue(connected.exists, app.debugDescription)
        app.buttons["Go to Chat"].tap()
    }

    func testFirstPageCappedOlderPagesLoadAndReadingPositionHolds() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(
            environment["OPENCLAW_IOS_HISTORY_PROOF"] == "1",
            "Requires the fork proof gateway (scripts/fork-ios-history-proof-gateway.mts)")
        let setupCode = try XCTUnwrap(environment["OPENCLAW_IOS_LIVE_SETUP_CODE"])
        continueAfterFailure = false

        let app = XCUIApplication()
        app.launchArguments = [
            "--openclaw-reset-onboarding",
            "--openclaw-initial-destination", "chat",
            "--openclaw-chat-session", Self.sessionKey,
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
        ]
        app.launch()
        self.connect(app, setupCode: setupCode)

        // The session opened through --openclaw-chat-session: the first,
        // byte-capped chat.history page must publish the newest rows.
        let transcript = app.descendants(matching: .any)["chat-transcript"].firstMatch
        XCTAssertTrue(transcript.waitForExistence(timeout: 60), app.debugDescription)
        XCTAssertTrue(
            self.waitForRow(in: transcript, timeout: 90) { $0.index == Self.newestIndex },
            "first page did not publish the newest row: \(app.debugDescription)")
        self.capture("history-first-page-loaded", in: app)
        print("HISTORY_PAGE_PROOF phase=first-page newest-visible=1")

        // Older-page continuity: the status bar jumps to the top of the loaded rows, and each swipe
        // moves further up, until a row from beyond the first page is on screen.
        let clock = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            .statusBars.staticTexts.firstMatch
        var rounds = 0
        var oldest = Self.newestIndex
        while oldest > Self.olderPageIndex, rounds < 40 {
            if clock.exists { clock.tap() }
            sleep(2)
            transcript.swipeDown(velocity: .fast)
            sleep(1)
            oldest = self.visibleRows(in: transcript).first?.index ?? oldest
            rounds += 1
            print("HISTORY_PAGE_PROOF phase=scrolling round=\(rounds) oldest-visible=M\(oldest)")
        }
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertLessThanOrEqual(oldest, Self.olderPageIndex, "older page did not load after \(rounds) rounds")
        self.capture("history-older-page-loaded", in: app)
        print("HISTORY_PAGE_PROOF phase=older-page rounds=\(rounds) oldest-visible=M\(oldest)")

        // Reading position: the row being read must stay put while any in-flight page settles.
        let anchor = try XCTUnwrap(self.visibleRows(in: transcript).last, "no proof row on screen")
        sleep(5)
        let settled = try XCTUnwrap(
            self.visibleRows(in: transcript).first { $0.index == anchor.index },
            "M\(anchor.index) left the screen without any input")
        let drift = abs(settled.frame.minY - anchor.frame.minY)
        self.capture("history-reading-position-held", in: app)
        print("HISTORY_PAGE_PROOF phase=reading-position row=M\(anchor.index) driftPt=\(drift)")
        XCTAssertLessThan(drift, 20, "the reading position moved without any input")

        // The newest rows must still be reachable after paging back.
        let jump = app.buttons["Jump to latest reply"]
        XCTAssertTrue(jump.waitForExistence(timeout: 15))
        jump.tap()
        XCTAssertTrue(
            self.waitForRow(in: transcript, timeout: 30) { $0.index == Self.newestIndex },
            "could not return to the newest row")
        self.capture("history-returned-to-newest", in: app)
        print("HISTORY_PAGE_PROOF phase=returned-to-newest")
    }
}

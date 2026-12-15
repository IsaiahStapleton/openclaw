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
    private static let sessionLabel = "History proof chat"
    private static let newestIndex = 799
    /// The capped first page ends at M724 for this seed, so any row at or below this index can only
    /// have come from an older page.
    private static let olderPageIndex = 700

    private struct ProofRow {
        let index: Int
        let part: Int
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
            for text in [node.label, node.value as? String ?? ""] where node.frame.intersects(viewport) {
                for piece in text.components(separatedBy: "HISTORY-PROOF-M").dropFirst() {
                    // "799-P3 ..." becomes 7993, so a paragraph keeps its own frame.
                    let digits = piece.prefix(6).replacingOccurrences(of: "-P", with: "")
                    if let key = Int(digits), rows[key] == nil {
                        rows[key] = node.frame
                    }
                }
            }
            for child in node.children {
                visit(child)
            }
        }
        visit(root)
        return rows.map { ProofRow(index: $0.key / 10, part: $0.key % 10, frame: $0.value) }
            .sorted { ($0.index, $0.part) < ($1.index, $1.part) }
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

        // The app stages the link until Connect is tapped, then either shows a success step or goes
        // straight to the chat. The chat behind the wizard has its own Connect button and menu, so
        // only act on controls that are reachable.
        let finish = app.buttons["Go to Chat"]
        let menu = app.buttons.matching(identifier: "RootTabs.Sidebar.Show").firstMatch
        let deadline = Date().addingTimeInterval(300)
        var confirmed = false
        while Date() < deadline {
            if finish.exists, finish.isHittable { finish.tap() }
            if confirmed, menu.exists, menu.isHittable { break }
            self.allowLocalNetworkIfAsked(timeout: 2)
            if !confirmed, app.buttons["Use Manual Setup"].exists {
                let connect = app.buttons.matching(NSPredicate(format: "label == %@", "Connect"))
                    .allElementsBoundByIndex.last(where: { $0.isHittable })
                if let connect {
                    self.capture("history-setup-link-staged", in: app)
                    connect.tap()
                    confirmed = true
                } else {
                    app.swipeUp()
                }
            }
        }
        XCTAssertTrue(menu.exists && menu.isHittable, app.debugDescription)
        self.capture("history-paired", in: app)
    }

    /// Opens the seeded chat the way a reader does: sidebar, search, tap the row.
    private func openProofChat(_ app: XCUIApplication) {
        // The default chat must finish its own load first, so the trace separates the two openings.
        sleep(20)
        let menu = app.buttons.matching(identifier: "RootTabs.Sidebar.Show").firstMatch
        let search = app.buttons["RootTabs.Sidebar.Search"]
        for _ in 0..<5 where !(search.exists && search.isHittable) {
            if menu.exists, menu.isHittable { menu.tap() }
            sleep(3)
        }
        XCTAssertTrue(search.isHittable, app.debugDescription)
        self.capture("history-sidebar", in: app)
        search.tap()
        let searchField = app.searchFields.firstMatch
        let field = searchField.waitForExistence(timeout: 15) ? searchField : app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 15), app.debugDescription)
        field.tap()
        field.typeText(Self.sessionLabel)
        let rows = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH[c] %@", Self.sessionLabel))
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 30), app.debugDescription)
        self.capture("history-search-result", in: app)
        print("HISTORY_PAGE_PROOF phase=opening-chat")
        for _ in 0..<5 where search.exists || field.exists {
            rows.allElementsBoundByIndex.first(where: { $0.isHittable })?.tap()
            sleep(5)
            if !field.exists || !field.isHittable { break }
        }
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
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
        ]
        app.launch()
        self.connect(app, setupCode: setupCode)

        // Opening the large chat subscribes to it, and the byte-capped page bundled with that
        // subscription must publish the newest rows.
        self.openProofChat(app)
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
            self.visibleRows(in: transcript).first { $0.index == anchor.index && $0.part == anchor.part },
            "M\(anchor.index) left the screen without any input")
        let drift = abs(settled.frame.minY - anchor.frame.minY)
        self.capture("history-reading-position-held", in: app)
        print("HISTORY_PAGE_PROOF phase=reading-position row=M\(anchor.index)-P\(anchor.part) driftPt=\(drift)")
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

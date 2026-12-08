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
    private static let newestMarker = "HISTORY-PROOF-M799"
    private static let olderMarker = "HISTORY-PROOF-M700"

    private func messageRow(_ marker: String, in app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", marker)).firstMatch
    }

    private func capture(_ name: String, in app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        self.add(attachment)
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

        XCTAssertTrue(app.buttons["Continue"].waitForExistence(timeout: 15))
        app.buttons["Continue"].tap()
        // The first Continue requests Local Network access; allow it once.
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let alert = springboard.alerts.firstMatch
        if alert.waitForExistence(timeout: 8) {
            let allow = alert.buttons["Allow"]
            XCTAssertTrue(allow.waitForExistence(timeout: 3))
            allow.tap()
        }
        XCTAssertTrue(app.buttons["Connect Manually"].waitForExistence(timeout: 10))
        app.buttons["Connect Manually"].tap()
        let setup = app.textFields["Enter setup code"]
        XCTAssertTrue(setup.waitForExistence(timeout: 5))
        setup.tap()
        setup.typeText(setupCode)
        app.buttons["Apply"].tap()
        XCTAssertTrue(app.staticTexts["You're connected"].waitForExistence(timeout: 60))
        app.buttons["Go to Chat"].tap()

        // The session opened through --openclaw-chat-session: the first,
        // byte-capped chat.history page must publish the newest rows.
        let transcript = app.descendants(matching: .any)["chat-transcript"].firstMatch
        XCTAssertTrue(transcript.waitForExistence(timeout: 30), app.debugDescription)
        let newest = self.messageRow(Self.newestMarker, in: app)
        XCTAssertTrue(newest.waitForExistence(timeout: 30), "first page did not publish the newest row")
        self.capture("history-first-page-loaded", in: app)
        print("HISTORY_PAGE_PROOF phase=first-page newest-visible=1")

        // Older-page continuity: scroll toward older rows until a marker from
        // beyond the first page's byte budget loads.
        let older = self.messageRow(Self.olderMarker, in: app)
        var swipes = 0
        while !(older.exists && older.isHittable) && swipes < 80 {
            transcript.swipeDown(velocity: .fast)
            swipes += 1
        }
        XCTAssertTrue(
            older.waitForExistence(timeout: 15),
            "older page did not load after \(swipes) swipes")
        self.capture("history-older-page-loaded", in: app)
        print("HISTORY_PAGE_PROOF phase=older-page swipes=\(swipes) older-visible=1")

        // Reading position preserved: one more slow swipe, then the topmost
        // visible proof row must stay put while the next older page inserts
        // above it, and the view must not jump back to the newest row.
        transcript.swipeDown(velocity: .slow)
        let visibleRows = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "HISTORY-PROOF-M"))
        let anchor = try XCTUnwrap(
            visibleRows.allElementsBoundByIndex.first(where: { $0.isHittable }),
            "no proof row visible after the anchor swipe")
        let anchorTop = anchor.frame.minY
        sleep(3)
        XCTAssertTrue(anchor.exists, "the anchored row disappeared when the older page loaded")
        XCTAssertLessThan(
            abs(anchor.frame.minY - anchorTop),
            120,
            "the reading position jumped when the older page loaded")
        XCTAssertFalse(
            newest.isHittable,
            "the transcript jumped back to the newest row when the older page loaded")
        self.capture("history-reading-position-held", in: app)
        print(
            "HISTORY_PAGE_PROOF phase=reading-position anchorDrift=\(abs(anchor.frame.minY - anchorTop))")

        // Continuity back toward the newest rows: paging must work in both
        // directions over the loaded history.
        var backSwipes = 0
        while !newest.isHittable && backSwipes < 120 {
            transcript.swipeUp(velocity: .fast)
            backSwipes += 1
        }
        XCTAssertTrue(newest.waitForExistence(timeout: 5), "newest row lost after scrolling back")
        XCTAssertTrue(newest.isHittable, "could not scroll back to the newest row")
        self.capture("history-scrolled-back-to-newest", in: app)
        print("HISTORY_PAGE_PROOF phase=scrolled-back backSwipes=\(backSwipes)")
    }
}

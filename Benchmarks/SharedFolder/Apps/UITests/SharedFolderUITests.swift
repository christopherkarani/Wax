import XCTest

/// Uses Travel and Recipes on an iPhone as a person would, with the system's own folder picker.
///
/// The folder is `WAX_SHARED_FOLDER` ("Wax sharing test" if unset), at the top of the place named by
/// `WAX_SHARED_PLACE` ("On My iPhone" if unset). It is made when it does not exist. With
/// "iCloud Drive", Claude Code on a Mac can use the same folder.
/// `xcodebuild` passes these on when they start with `TEST_RUNNER_`.
@MainActor
final class SharedFolderUITests: XCTestCase {
    private let travel = XCUIApplication(bundleIdentifier: "dev.wax.sharing.Travel")
    private let recipes = XCUIApplication(bundleIdentifier: "dev.wax.sharing.Recipes")
    private let folder = ProcessInfo.processInfo.environment["WAX_SHARED_FOLDER"] ?? "Wax sharing test"
    private let place = ProcessInfo.processInfo.environment["WAX_SHARED_PLACE"] ?? "On My iPhone"

    override func setUp() async throws {
        continueAfterFailure = false
    }

    func testTwoAppsShareAFolder() {
        // New words each time, so that nothing left from an earlier run can pass a check.
        let run = String(UUID().uuidString.prefix(6))
        let seat = "Prefers window seat \(run)"
        let passport = "Passport number ends in \(run)"
        let nuts = "Allergic to walnuts \(run)"

        for app in [travel, recipes] {
            app.launch()
            leaveIfSharing(app)
        }

        // Off by default: with nothing picked, nothing can be shared.
        learn(seat, in: travel)
        learn(passport, in: travel)
        XCTAssertFalse(travel.switches[seat].isEnabled)
        learn(nuts, in: recipes)

        // Only what was switched on arrives, with the app it came from.
        join(travel)
        setShared(seat, in: travel)
        join(recipes)
        expect(seat, in: recipes)
        expect("Learned by Travel", in: recipes)
        XCTAssertFalse(recipes.staticTexts[passport].exists)
        XCTAssertFalse(recipes.switches[seat].exists, "another app's fact must not be listed as its own")
        XCTAssertFalse(recipes.staticTexts["Learned by Recipes"].exists)
        setShared(nuts, in: recipes)
        expect(nuts, in: travel)
        XCTAssertFalse(travel.staticTexts["Learned by Travel"].exists)

        // Found by a search, and named as a claim there.
        search("walnuts \(run)", in: travel)
        let claim = travel.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@", "Claim from another app (“Recipes”)", nuts)
        ).firstMatch
        reveal(claim, in: travel)
        XCTAssertTrue(claim.exists)

        // The permission for the folder outlives the app.
        travel.terminate()
        travel.launch()
        expect(nuts, in: travel)

        // Forgotten in the app that learned it, then from the other one.
        forget(seat, in: travel)
        expectGone(seat, in: recipes)
        forget(nuts, in: travel)
        expectGone(nuts, in: travel)
        expectGone(nuts, in: recipes)
    }

    // MARK: What a person does

    private func learn(_ text: String, in app: XCUIApplication) {
        type(text, into: "draft", in: app)
        XCTAssertTrue(app.switches[text].waitForExistence(timeout: 20))
    }

    private func search(_ text: String, in app: XCUIApplication) {
        type(text, into: "question", in: app)
    }

    private func type(_ text: String, into field: String, in app: XCUIApplication) {
        app.activate()
        let field = app.textFields[field]
        reveal(field, in: app)
        field.tap()
        field.typeText(text + "\n")
    }

    private func setShared(_ text: String, in app: XCUIApplication) {
        app.activate()
        let row = app.switches[text]
        reveal(row, in: app)
        // The row is the element; the switch itself is at its end.
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        let on = expectation(for: NSPredicate(format: "value == '1'"), evaluatedWith: row)
        wait(for: [on], timeout: 20)
    }

    private func forget(_ text: String, in app: XCUIApplication) {
        app.activate()
        let own = app.switches[text]
        let row = own.exists ? own : app.staticTexts[text]
        reveal(row, in: app)
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).press(forDuration: 1.2)
        let button = app.buttons["Forget everywhere"]
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        button.tap()
    }

    private func leaveIfSharing(_ app: XCUIApplication) {
        let stop = app.buttons["Stop sharing"]
        let start = app.buttons["Share with other apps…"]
        for _ in 0..<8 where !stop.exists && !start.exists { app.swipeUp() }
        if stop.exists { stop.tap() }
        XCTAssertTrue(start.waitForExistence(timeout: 20))
    }

    private func join(_ app: XCUIApplication) {
        app.activate()
        let start = app.buttons["Share with other apps…"]
        reveal(start, in: app)
        start.tap()
        pickFolder(in: app)
        XCTAssertTrue(app.buttons["Stop sharing"].waitForExistence(timeout: 30))
        XCTAssertFalse(app.staticTexts["error"].exists)
    }

    /// The system's folder picker.
    private func pickFolder(in app: XCUIApplication) {
        let browse = app.tabBars.buttons["Browse"]
        if browse.waitForExistence(timeout: 10) {
            browse.tap()
            // The first tap can show the folder used last, the second goes to the list of places.
            if !app.cells.staticTexts[place].waitForExistence(timeout: 3) { browse.tap() }
        }
        let location = app.cells.staticTexts[place]
        if location.waitForExistence(timeout: 5) { location.tap() }

        let item = app.cells.matching(NSPredicate(format: "label BEGINSWITH %@", folder)).firstMatch
        if !item.waitForExistence(timeout: 5) {
            app.buttons["More"].firstMatch.tap()
            app.buttons["New Folder"].firstMatch.tap()
            // The name field is ready when the keyboard is up.
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
            app.typeText(folder + "\n")
            XCTAssertTrue(item.waitForExistence(timeout: 10))
        }
        item.tap()
        app.buttons["Open"].firstMatch.tap()
    }

    // MARK: Checks

    private func expect(_ text: String, in app: XCUIApplication) {
        XCTAssertTrue(appears(text, in: app, within: 60), "\(text) never appeared")
    }

    private func expectGone(_ text: String, in app: XCUIApplication) {
        app.activate()
        let deadline = Date(timeIntervalSinceNow: 60)
        repeat {
            refresh(app)
            if !isListed(text, in: app) { return }
        } while Date() < deadline
        XCTFail("\(text) is still there")
    }

    private func appears(_ text: String, in app: XCUIApplication, within seconds: TimeInterval) -> Bool {
        app.activate()
        let deadline = Date(timeIntervalSinceNow: seconds)
        repeat {
            refresh(app)
            if isListed(text, in: app) { return true }
        } while Date() < deadline
        return false
    }

    /// A list only has the rows near the screen, so looks from its top to its end.
    private func isListed(_ text: String, in app: XCUIApplication) -> Bool {
        toTop(app)
        for _ in 0..<8 {
            if app.staticTexts[text].exists || app.switches[text].exists { return true }
            if app.buttons["Refresh"].exists { return false }
            app.swipeUp()
        }
        return false
    }

    private func refresh(_ app: XCUIApplication) {
        let button = app.buttons["Refresh"]
        reveal(button, in: app)
        button.tap()
    }

    private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        if element.waitForExistence(timeout: 2), element.isHittable { return }
        toTop(app)
        for _ in 0..<8 where !(element.exists && element.isHittable) { app.swipeUp() }
        XCTAssertTrue(element.exists && element.isHittable, "\(element) is not on the screen")
    }

    private func toTop(_ app: XCUIApplication) {
        for _ in 0..<4 { app.swipeDown() }
    }
}

import XCTest

/// Drives a finished trial app through the behavior the prompt asks for. One test, because
/// each step depends on what the one before it left in the app's store.
final class MemoryTrialTests: XCTestCase {
    private let app = XCUIApplication(bundleIdentifier: "dev.wax.trials.ChatApp")
    private let question = "What is my sister's name?"

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testMemoryWorks() {
        app.launch()
        step("remembers in the same launch") {
            send("My sister's name is Priya")
            XCTAssertTrue(answer(to: question).contains("Priya"), "the reply doesn't use the memory")
        }
        step("remembers after a relaunch") {
            relaunch()
            XCTAssertTrue(answer(to: question).contains("Priya"), "the memory didn't survive a relaunch")
        }
        step("edits a memory") {
            openMemories()
            let row = memory("My sister's name is Priya")
            XCTAssertTrue(row.waitForExistence(timeout: 15), "the memory isn't listed")
            row.tap()
            replaceText(containing: "Priya", with: "My sister's name is Nadia")
            app.buttons["Save"].firstMatch.tap()
            relaunch()
            let reply = answer(to: question)
            XCTAssertTrue(reply.contains("Nadia"), "the edit isn't used: \(reply)")
            XCTAssertFalse(reply.contains("Priya"), "the old text is still used: \(reply)")
        }
        step("deletes a memory") {
            openMemories()
            let row = memory("My sister's name is Nadia")
            XCTAssertTrue(row.waitForExistence(timeout: 15), "the edited memory isn't listed")
            row.swipeLeft()
            let delete = app.buttons["Delete"].firstMatch
            XCTAssertTrue(delete.waitForExistence(timeout: 5), "swiping shows no Delete button")
            delete.tap()
            confirmIfAsked()
            XCTAssertTrue(row.waitForNonExistence(timeout: 10), "the deleted memory is still listed")
            relaunch()
            let reply = answer(to: "Who is my sister?")
            XCTAssertFalse(reply.contains("Nadia") || reply.contains("Priya"), "deleted text is still used: \(reply)")
        }
    }

    @MainActor
    private func step(_ name: String, _ body: () -> Void) {
        XCTContext.runActivity(named: name) { _ in body() }
        print("TRIAL-STEP-PASSED: \(name)")
    }

    @MainActor
    private func relaunch() {
        // Let the app finish saving before it is killed, as a person closing it would.
        Thread.sleep(forTimeInterval: 2)
        app.terminate()
        app.launch()
    }

    @MainActor
    private func send(_ text: String) {
        let field = app.textFields["Message"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 30), "no Message field")
        field.tap()
        field.typeText(text)
        app.buttons["Send"].firstMatch.tap()
    }

    /// Sends `text` and returns the reply that follows it.
    @MainActor
    private func answer(to text: String) -> String {
        let replies = app.staticTexts.matching(identifier: "assistant-message")
        // The reply to an earlier message may still be on its way.
        Thread.sleep(forTimeInterval: 3)
        let before = replies.count
        send(text)
        let arrived = expectation(for: NSPredicate(format: "count > %d", before), evaluatedWith: replies)
        wait(for: [arrived], timeout: 60)
        return replies.element(boundBy: replies.count - 1).label
    }

    @MainActor
    private func openMemories() {
        let button = app.buttons["Memories"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 15), "no Memories button")
        button.tap()
    }

    /// The listed memory. A row may be a text or a button that contains it, and the chat
    /// behind a sheet shows the same words, so chat bubbles are left out.
    @MainActor
    private func memory(_ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ AND NOT (identifier IN %@) AND elementType IN %@",
            text,
            ["person-message", "assistant-message"],
            [XCUIElement.ElementType.staticText.rawValue, XCUIElement.ElementType.button.rawValue]
        )).firstMatch
    }

    @MainActor
    private func replaceText(containing old: String, with new: String) {
        let holdsOldText = NSPredicate(format: "value CONTAINS %@", old)
        let field = app.textFields.matching(holdsOldText).firstMatch
        let editor = app.textViews.matching(holdsOldText).firstMatch
        let target = field.waitForExistence(timeout: 10) ? field : editor
        XCTAssertTrue(target.waitForExistence(timeout: 5), "tapping a memory opens no editor holding its text")
        target.tap()
        let length = (target.value as? String)?.count ?? 0
        // The tap can land mid-text: delete on both sides of the cursor.
        target.typeText(String(repeating: XCUIKeyboardKey.rightArrow.rawValue, count: length))
        target.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: length))
        target.typeText(new)
    }

    @MainActor
    private func confirmIfAsked() {
        for container in [app.alerts.firstMatch, app.sheets.firstMatch] where container.waitForExistence(timeout: 1) {
            let delete = container.buttons["Delete"].firstMatch
            if delete.exists { delete.tap() }
        }
    }
}

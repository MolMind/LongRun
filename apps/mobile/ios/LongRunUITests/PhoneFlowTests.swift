import XCTest

@MainActor final class PhoneFlowTests: XCTestCase {
    private func launch(_ demo: Bool = true) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        if demo { app.launchArguments.append("--demo") }
        app.launch()
        return app
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @discardableResult
    private func tap(_ id: String, _ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line)
        -> XCUIElement
    {
        let target = app.buttons[id]
        XCTAssertTrue(target.exists || target.waitForExistence(timeout: 6), "找不到 \(id)", file: file, line: line)
        XCTAssertTrue(target.isEnabled, "\(id) 已禁用", file: file, line: line)
        target.tap()
        return target
    }

    func testInboxDecisionAndReceipt() {
        let app = launch()
        XCTAssertTrue(app.buttons["task.macbook.main.landing"].waitForExistence(timeout: 6))
        capture("01-inbox")
        tap("task.macbook.main.landing", app)
        XCTAssertTrue(app.buttons["submit"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["submit"].isEnabled)
        tap("choice.侧边栏导航", app)
        capture("02-decision")
        tap("submit", app)
        XCTAssertTrue(app.descendants(matching: .any)["receipt.submitted"].waitForExistence(timeout: 2))
        capture("03-receipt")
        XCTAssertFalse(app.buttons["submit"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["receipt.observed"].waitForExistence(timeout: 7))
        XCTAssertTrue(app.buttons["control.pause"].exists)
        tap("tab.inbox", app)
        XCTAssertFalse(app.buttons["task.macbook.main.landing"].exists)
        tap("task.macbook.main.night", app)
        XCTAssertTrue(app.buttons["approval.approve"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["submit"].isEnabled)
        tap("approval.reject", app)
        capture("04-approval")
        tap("submit", app)
        XCTAssertTrue(app.descendants(matching: .any)["receipt.observed"].waitForExistence(timeout: 7))
        tap("tab.inbox", app)
        XCTAssertTrue(app.staticTexts["暂无待处理事项"].waitForExistence(timeout: 3))
    }

    func testDeviceSwitchAndOffline() {
        let app = launch()
        tap("tab.accounts", app)
        XCTAssertTrue(app.descendants(matching: .any)["account.yu"].waitForExistence(timeout: 4))
        capture("05-accounts")
        tap("switchDevice", app)
        XCTAssertTrue(app.buttons["select.macmini"].waitForExistence(timeout: 3))
        capture("06-switch")
        tap("select.macmini", app)
        XCTAssertTrue(app.descendants(matching: .any)["account.home2"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.descendants(matching: .any)["account.design"].exists)
        tap("tab.pools", app)
        XCTAssertTrue(app.buttons["pool.home"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["pool.new"].exists)
        tap("tab.devices", app)
        XCTAssertTrue(app.buttons["device.macbook"].waitForExistence(timeout: 3))
        capture("07-devices")
        tap("device.macbook", app)
        XCTAssertTrue(app.buttons["session.main.research"].waitForExistence(timeout: 3))
        capture("08-codex")
        tap("back", app)
        tap("device.macmini", app)
        tap("session.main.adapter", app)
        XCTAssertTrue(app.staticTexts["本轮已结束"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["submit"].exists)
        tap("本轮结果", app)
        XCTAssertTrue(app.staticTexts["已整理本轮的接口兼容性结论，供你查看。"].waitForExistence(timeout: 3))
        capture("09-offline")
        tap("tab.inbox", app)
        tap("task.macbook.main.night", app)
        XCTAssertTrue(app.buttons["approval.reject"].waitForExistence(timeout: 3))
        XCTAssertEqual(app.buttons["switchDevice"].value as? String, "MacBook Pro · 工作室")
    }

    func testPoolCreationMoveAndCancel() {
        let app = launch()
        tap("tab.pools", app)
        XCTAssertTrue(app.buttons["pool.studio"].waitForExistence(timeout: 3))
        capture("10-pools")
        tap("pool.new", app)
        let input = app.textFields["pool.name"]
        XCTAssertTrue(input.waitForExistence(timeout: 3))
        input.tap()
        input.typeText("QA\n")
        tap("member.yu", app)
        tap("member.design", app)
        capture("11-members")
        tap("pool.save", app)
        let pool = app.buttons.matching(NSPredicate(format: "label CONTAINS 'QA'")).firstMatch
        XCTAssertTrue(pool.waitForExistence(timeout: 4))
        if !pool.isHittable { app.swipeUp() }
        pool.tap()
        XCTAssertTrue(app.buttons["member.yu"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["member.yu"].isSelected)
        tap("member.yu", app)
        tap("关闭", app)
        tap("pool.studio", app)
        XCTAssertTrue(app.buttons["member.yu"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["member.yu"].isSelected)
    }

    private func addStudio(to app: XCUIApplication, granting scope: String) {
        tap("tab.devices", app)
        tap("pair", app)
        tap("pair.sample", app)
        let toggle = app.switches["scope." + scope]
        XCTAssertTrue(toggle.waitForExistence(timeout: 4))
        XCTAssertEqual(toggle.value as? String, "0")
        toggle.switches.firstMatch.exists ? toggle.switches.firstMatch.tap() : toggle.tap()
        XCTAssertEqual(toggle.value as? String, "1")
        if scope == "decision.submit" { capture("12-scopes") }
        tap("pair.accept", app)
        XCTAssertTrue(app.buttons["pair.approveSample"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["device.extra"].exists)
        tap("pair.approveSample", app)
        tap("pair.done", app)
        tap("device.extra", app)
        XCTAssertTrue(app.buttons["session.main.landing"].waitForExistence(timeout: 4))
    }

    func testFollowUpHasSeparateGrantAndDoesNotApprovePendingRequest() {
        let app = launch()
        addStudio(to: app, granting: "session.control")
        tap("session.main.landing", app)
        XCTAssertTrue(app.staticTexts["当前仅可查看"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["submit"].exists)
        tap("back", app)
        tap("session.design.landing", app)
        XCTAssertTrue(app.staticTexts["本轮已结束"].waitForExistence(timeout: 3))
        let field = app.descendants(matching: .any)["answer"]
        XCTAssertTrue(field.waitForExistence(timeout: 4))
        XCTAssertEqual(app.buttons["submit"].label, "发送追问")
        XCTAssertFalse(app.buttons["submit"].isEnabled)
        field.tap()
        field.typeText("Check again")
        XCTAssertTrue(app.buttons["submit"].isEnabled)
        capture("19-followup")
        tap("submit", app)
        XCTAssertTrue(app.descendants(matching: .any)["receipt.observed"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["tab.inbox"].waitForExistence(timeout: 4))
        tap("tab.inbox", app)
        XCTAssertTrue(app.buttons["task.extra.main.landing"].waitForExistence(timeout: 3))
        tap("tab.accounts", app)
        XCTAssertTrue(app.staticTexts["此 Mac 未授权查看账号"].waitForExistence(timeout: 3))
    }

    func testPairingRequiresApprovalAndSeparatesSameIDs() {
        let app = launch()
        addStudio(to: app, granting: "decision.submit")
        capture("15-instances")
        XCTAssertTrue(app.buttons["session.design.landing"].exists)
        tap("session.design.landing", app)
        XCTAssertTrue(app.staticTexts["首页改版"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.staticTexts["本轮已结束"].exists)
        XCTAssertFalse(app.buttons["submit"].exists)
        tap("tab.inbox", app)
        XCTAssertTrue(app.buttons["task.macbook.main.landing"].waitForExistence(timeout: 4))
        tap("task.extra.main.landing", app)
        XCTAssertEqual(app.buttons["switchDevice"].value as? String, "Mac Studio · 设计室")
        XCTAssertTrue(app.staticTexts["还需要补充哪些说明？"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["submit"].isEnabled)
        let text = app.descendants(matching: .any)["answer"]
        XCTAssertTrue(text.waitForExistence(timeout: 3))
        text.tap()
        text.typeText("QA draft")
        XCTAssertTrue(app.buttons["tab.devices"].waitForNonExistence(timeout: 2))
        capture("18-draft")
        XCTAssertTrue(app.buttons["submit"].isEnabled)
        XCTAssertTrue(app.buttons["submit"].isHittable)
        if !app.buttons["back"].isHittable { app.swipeDown() }
        tap("back", app)
        tap("session.main.landing", app)
        XCTAssertTrue(app.descendants(matching: .any)["answer"].waitForExistence(timeout: 3))
        XCTAssertEqual(app.descendants(matching: .any)["answer"].value as? String, "QA draft")
        XCTAssertTrue(app.buttons["tab.devices"].waitForExistence(timeout: 3))
        tap("submit", app)
        XCTAssertTrue(app.descendants(matching: .any)["receipt.observed"].waitForExistence(timeout: 8))
        tap("back", app)
        tap("back", app)
        XCTAssertTrue(app.buttons["device.extra"].waitForExistence(timeout: 3))
    }

    func testPauseResumeRequiresSeparateConfirmations() {
        let app = launch()
        tap("tab.devices", app)
        tap("device.macbook", app)
        tap("session.main.research", app)
        tap("control.pause", app)
        XCTAssertTrue(app.buttons["确认暂停"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.descendants(matching: .any)["receipt.submitted"].exists)
        tap("确认暂停", app)
        XCTAssertTrue(app.buttons["control.resume"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["已暂停"].exists)
        tap("control.resume", app)
        tap("确认继续", app)
        XCTAssertTrue(app.buttons["control.pause"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["仍在执行"].exists)
    }

    func testFirstRunAndScanFallback() throws {
        let app = launch(false)
        guard app.buttons["pair"].waitForExistence(timeout: 4) else { throw XCTSkip("已有设备，保留本机配对") }
        capture("13-first-run")
        tap("pair", app)
        XCTAssertTrue(app.buttons["pair.scan"].waitForExistence(timeout: 4))
        capture("14-pair")
        XCTAssertTrue(app.staticTexts["pair.error"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.textFields["pair.code"].exists)
        XCTAssertFalse(app.textFields["pair.relay"].exists)
    }
}

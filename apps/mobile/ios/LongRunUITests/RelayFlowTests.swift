#if LONGRUN_RELAY_TEST
    import XCTest

    /// This test uses the regular non-demo screens, secure storage, and a short code from the WSS fixture.
    @MainActor final class RelayFlowTests: XCTestCase {
        func testLiveScreensAndRevoke() throws {
            continueAfterFailure = false
            let app = XCUIApplication()
            let port = try XCTUnwrap(ProcessInfo.processInfo.environment["LONGRUN_FIXTURE_PORT"])
            app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
            app.launchArguments.append("--relay-fixture")
            app.launchEnvironment["LONGRUN_FIXTURE_PORT"] = port
            app.launch()

            func tap(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
                let button = app.buttons[id]
                XCTAssertTrue(button.exists || button.waitForExistence(timeout: 8), id, file: file, line: line)
                if !button.isHittable { app.swipeUp() }
                button.tap()
            }
            func capture(_ name: String) {
                let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                attachment.name = name
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            tap("pair")
            let decisions = app.switches["scope.decision.submit"]
            XCTAssertTrue(decisions.waitForExistence(timeout: 15))
            XCTAssertEqual(decisions.value as? String, "0")
            let toggle = decisions.switches.firstMatch
            if toggle.exists { toggle.tap() } else { decisions.tap() }
            XCTAssertEqual(decisions.value as? String, "1")
            capture("16-network-review")
            tap("pair.accept")
            tap("pair.done")
            tap("tab.inbox")
            tap("task.mobile.main.landing")
            tap("choice.侧边栏")
            tap("submit")
            XCTAssertTrue(app.descendants(matching: .any)["receipt.observed"].waitForExistence(timeout: 6))
            capture("17-network-observed")
            tap("tab.devices")
            tap("device.mobile")
            tap("deviceInfo")
            tap("revoke")
            let confirm = app.buttons["确认撤销"]
            XCTAssertTrue(confirm.waitForExistence(timeout: 4))
            confirm.tap()
            XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 6))
            XCTAssertTrue(app.alerts.staticTexts["测试 Mac · mobile 已撤销配对"].exists)
            app.alerts.buttons.firstMatch.tap()
            XCTAssertTrue(app.buttons["pair"].waitForExistence(timeout: 4))
            app.terminate()
            app.launch()
            XCTAssertTrue(app.buttons["pair"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["tab.devices"].exists)
        }
    }
#endif

import XCTest

final class CloudexUITests: XCTestCase {
    func testSentMessageEditorPreservesDraftAndResendsSelectedContent() {
        let app = sentMessageEditingApp()
        let composer = app.textViews["message-input"]
        composer.tap(); composer.typeText("unfinished parent draft")
        app.buttons["edit-message-ui-user-5"].tap()
        let editor = app.textViews["sent-message-edit-input"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        XCTAssertEqual(editor.value as? String, "检查第 6 轮消息")
        XCTAssertTrue(app.staticTexts["原消息图片.png"].exists)
        snapshot("sent-message-editor-prefilled")
        app.buttons["sent-message-edit-cancel"].tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "unfinished parent draft")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "attachment-thumbnail").firstMatch.exists)

        app.buttons["edit-message-ui-user-5"].tap()
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        replaceText(editor, with: "")
        XCTAssertTrue(app.buttons["sent-message-edit-send"].isEnabled, "A retained attachment alone is valid input")
        app.buttons["sent-message-edit-remove-attachment"].tap()
        XCTAssertFalse(app.buttons["sent-message-edit-send"].isEnabled)
        editor.typeText("revised question")
        app.buttons["sent-message-edit-send"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "修改后的回复：revised question")).firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "保留附件：0")).firstMatch.exists)
        XCTAssertNotEqual(composer.value as? String, "unfinished parent draft")
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "attachment-thumbnail").firstMatch.exists)
        snapshot("sent-message-edited-branch")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons.containing(.staticText, identifier: "布局回归 CV").firstMatch.waitForExistence(timeout: 5))
        app.buttons.containing(.staticText, identifier: "布局回归 CV").firstMatch.tap()
        XCTAssertTrue(app.staticTexts["检查第 6 轮消息"].waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "unfinished parent draft")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "attachment-thumbnail").firstMatch.exists)
    }

    func testSentMessageEditRejectionKeepsTextAndAttachments() {
        let app = sentMessageEditingApp(extraArguments: ["--ui-edit-message-reject-before-fork"])
        app.buttons["edit-message-ui-user-5"].tap()
        let editor = app.textViews["sent-message-edit-input"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        replaceText(editor, with: "keep revised text")
        app.buttons["sent-message-edit-send"].tap()
        XCTAssertTrue(app.staticTexts["sent-message-edit-error"].waitForExistence(timeout: 5))
        XCTAssertEqual(editor.value as? String, "keep revised text")
        XCTAssertTrue(app.staticTexts["原消息图片.png"].exists)
        XCTAssertTrue(app.buttons["sent-message-edit-send"].isEnabled)
        XCTAssertFalse(app.buttons["sent-message-edit-inspect-fork"].exists)
        app.buttons["sent-message-edit-send"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "修改后的回复：keep revised text")).firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "保留附件：1")).firstMatch.exists)
    }

    func testSentMessageEditRetryUsesCreatedFork() {
        let app = sentMessageEditingApp(extraArguments: ["--ui-edit-message-fail-once"])
        app.buttons["edit-message-ui-user-5"].tap()
        let editor = app.textViews["sent-message-edit-input"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        replaceText(editor, with: "retry the same branch")
        app.buttons["sent-message-edit-send"].tap()
        XCTAssertTrue(app.staticTexts["sent-message-edit-error"].waitForExistence(timeout: 5))
        XCTAssertEqual(editor.value as? String, "retry the same branch")
        XCTAssertTrue(app.buttons["sent-message-edit-send"].isEnabled)
        snapshot("sent-message-retry-preserved")
        app.buttons["sent-message-edit-send"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "修改后的回复：retry the same branch")).firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "保留附件：1")).firstMatch.exists)
    }

    func testUnconfirmedSentMessageEditRequiresHistoryCheck() {
        let app = sentMessageEditingApp(extraArguments: ["--ui-edit-message-unconfirmed"])
        app.buttons["edit-message-ui-user-5"].tap()
        let editor = app.textViews["sent-message-edit-input"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        replaceText(editor, with: "check before retry")
        app.buttons["sent-message-edit-send"].tap()
        XCTAssertTrue(app.staticTexts["sent-message-edit-error"].waitForExistence(timeout: 5))
        XCTAssertEqual(editor.value as? String, "check before retry")
        XCTAssertFalse(app.buttons["sent-message-edit-send"].isEnabled)
        XCTAssertTrue(app.buttons["sent-message-edit-inspect-fork"].isEnabled)
        snapshot("sent-message-unconfirmed")
        app.buttons["sent-message-edit-inspect-fork"].tap()
        XCTAssertTrue(app.staticTexts["修改后的分支"].waitForExistence(timeout: 5))
        XCTAssertFalse(editor.isHittable)
        let review = app.buttons["review-interrupted-send"]
        XCTAssertTrue(review.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["发送结果待确认"].exists)
        review.tap()
        app.buttons["恢复到输入框核对"].tap()
        XCTAssertTrue(review.waitForNonExistence(timeout: 5))
        XCTAssertEqual(app.textViews["message-input"].value as? String, "check before retry")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "attachment-thumbnail").firstMatch.exists)
    }

    private func sentMessageEditingApp(extraArguments: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-edit-message-fixture", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"] + extraArguments
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        app.buttons.containing(.staticText, identifier: "布局回归 CV").firstMatch.tap()
        XCTAssertTrue(app.buttons["edit-message-ui-user-5"].waitForExistence(timeout: 10))
        return app
    }

    private func replaceText(_ element: XCUIElement, with text: String) {
        element.tap()
        let current = element.value as? String ?? ""
        element.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count) + text)
    }

    func testSubagentsStayInsideParentAndOpenReadOnlyHistory() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-subagents-fixture", "--ui-all-details", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        XCTAssertFalse(app.buttons["subagent-row-ui-agent-research"].exists)
        XCTAssertFalse(app.staticTexts["探索"].exists, "Children must not appear as independent home conversations")
        app.buttons.containing(.staticText, identifier: "布局回归 CV").firstMatch.tap()
        let input = app.textViews["message-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap(); input.typeText("parent draft stays here")
        let summary = app.buttons["subagent-summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        XCTAssertTrue(summary.label.contains("1 运行中"))
        XCTAssertTrue(summary.label.contains("2 已完成"))
        XCTAssertTrue(summary.label.contains("1 失败"))
        XCTAssertTrue(summary.label.contains("1 已中断"))
        snapshot("subagents-parent-summary")
        summary.tap()
        XCTAssertTrue(app.buttons["subagent-row-ui-agent-research"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["subagent-status-ui-agent-research"].label, "运行中")
        XCTAssertEqual(app.staticTexts["subagent-status-ui-agent-audit"].label, "失败")
        XCTAssertEqual(app.staticTexts["subagent-status-ui-agent-stop"].label, "已中断")
        snapshot("subagents-directory-statuses")
        app.buttons["subagent-row-ui-agent-research"].tap()
        let childActivity = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "子智能体活动过程：探索")).firstMatch
        XCTAssertTrue(childActivity.waitForExistence(timeout: 10))
        XCTAssertFalse(app.textViews["message-input"].isHittable)
        XCTAssertFalse(app.buttons["发送消息"].isHittable)
        XCTAssertFalse(app.buttons["切换模型和推理强度"].isHittable)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "edit-message-")).allElementsBoundByIndex.contains { $0.isHittable })
        XCTAssertTrue(app.staticTexts["子智能体思考摘要"].isHittable)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "pwd")).allElementsBoundByIndex.contains { $0.isHittable })
        snapshot("subagents-child-readonly-history")
        let childSummary = app.buttons.matching(identifier: "subagent-summary").allElementsBoundByIndex.first { $0.isHittable }
        XCTAssertNotNil(childSummary); childSummary?.tap()
        XCTAssertTrue(app.buttons["subagent-row-ui-agent-nested"].waitForExistence(timeout: 5))
        app.buttons["subagent-row-ui-agent-nested"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "子智能体活动过程：资料整理")).firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.textViews["message-input"].isHittable)
        let process = app.buttons["process-toggle-ui-agent-nested-turn"]
        XCTAssertTrue(process.waitForExistence(timeout: 5)); process.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "pwd")).allElementsBoundByIndex.contains { $0.isHittable })
        snapshot("subagents-nested-readonly-history")
        let nestedClose = app.buttons.matching(identifier: "subagents-close").allElementsBoundByIndex.first { $0.isHittable }
        XCTAssertNotNil(nestedClose); nestedClose?.tap()
        XCTAssertTrue(childActivity.waitForExistence(timeout: 5))
        let parentClose = app.buttons.matching(identifier: "subagents-close").allElementsBoundByIndex.first { $0.isHittable }
        XCTAssertNotNil(parentClose); parentClose?.tap()
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, "parent draft stays here")
        app.buttons["subagents-complete-fixture"].tap()
        let completed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@ AND NOT label CONTAINS %@", "3 已完成", "运行中"), object: summary)
        wait(for: [completed], timeout: 5)
        summary.tap()
        XCTAssertEqual(app.staticTexts["subagent-status-ui-agent-research"].label, "已完成")
        snapshot("subagents-completed-update")
        app.buttons["subagents-close"].tap()
        XCTAssertEqual(input.value as? String, "parent draft stays here")
    }

    func testChatDetailSettingsPersistAndRestoreProcessContent() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-details-fixture", "-AppleLanguages", "(zh-Hans)"]
        app.launch()
        XCTAssertTrue(app.buttons["打开设置"].waitForExistence(timeout: 10))
        app.buttons["打开设置"].tap()
        let labels = ["显示历史过程入口", "显示思考摘要", "显示工具调用与文件改动", "显示中间进展", "显示时间与 Token 用量"]
        XCTAssertTrue(app.switches[labels[0]].waitForExistence(timeout: 5))
        app.switches[labels[0]].coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        let switchedOff = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '0'"), object: app.switches[labels[0]])
        wait(for: [switchedOff], timeout: 3)
        for label in labels { XCTAssertEqual(app.switches[label].value as? String, "0") }
        snapshot("chat-details-quiet-settings")
        app.buttons["完成"].tap()
        app.buttons["展开CV"].tap()
        app.buttons.containing(.staticText, identifier: "布局回归 CV").firstMatch.tap()
        XCTAssertTrue(app.staticTexts["最终回答始终可见"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["process-toggle-details-turn"].exists)
        snapshot("chat-details-quiet-answer")
        app.terminate()
        app.launchArguments.append("--ui-preserve-details")
        app.launch()
        XCTAssertTrue(app.buttons["打开设置"].waitForExistence(timeout: 10))
        app.buttons["打开设置"].tap()
        XCTAssertTrue(app.switches[labels[0]].waitForExistence(timeout: 5))
        for label in labels {
            let toggle = app.switches[label]
            XCTAssertEqual(toggle.value as? String, "0")
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
            let switchedOn = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '1'"), object: toggle)
            wait(for: [switchedOn], timeout: 3)
        }
        snapshot("chat-details-full-settings")
        app.buttons["完成"].tap()
        app.buttons["展开CV"].tap()
        app.buttons.containing(.staticText, identifier: "布局回归 CV").firstMatch.tap()
        let process = app.buttons["process-toggle-details-turn"]
        XCTAssertTrue(process.waitForExistence(timeout: 10)); process.tap()
        XCTAssertTrue(app.staticTexts["可选思考摘要"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["可选中间进展"].exists)
        XCTAssertTrue(app.staticTexts["最终回答始终可见"].exists)
        snapshot("chat-details-expanded-restored")
        app.terminate()
        app.launchArguments.removeAll { $0 == "--ui-preserve-details" }
        app.launch() // Leave the simulator at the normal defaults for other tests.
    }

    func testOpeningActivityWithDefaultDisplayShowsToolsAndProgressOnlyOnDemand() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-details-fixture", "-AppleLanguages", "(zh-Hans)"]
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        app.buttons.containing(.staticText, identifier: "布局回归 CV").firstMatch.tap()
        let process = app.buttons["process-toggle-details-turn"]
        XCTAssertTrue(process.waitForExistence(timeout: 8))
        let command = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "pwd")).firstMatch
        XCTAssertFalse(command.exists)
        XCTAssertFalse(app.staticTexts["可选中间进展"].exists)
        process.tap()
        XCTAssertTrue(app.staticTexts["可选中间进展"].waitForExistence(timeout: 5))
        XCTAssertTrue(command.exists)
        XCTAssertFalse(app.staticTexts["可选思考摘要"].exists)
        XCTAssertFalse(app.staticTexts["过程细节已在设置中隐藏"].exists)
        XCTAssertFalse(app.buttons["滚动到最新消息"].exists)
        process.tap()
        XCTAssertTrue(command.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["可选中间进展"].exists)
    }

    func testActiveChatDetailVisibility() {
        continueAfterFailure = false
        for all in [false, true] {
            let app = XCUIApplication()
            app.launchArguments = ["--ui-fixture", "--ui-details-fixture", "--ui-details-active", "-AppleLanguages", "(zh-Hans)"]
            if all { app.launchArguments.append("--ui-all-details") }
            app.launch()
            XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
            app.buttons["展开CV"].tap()
            app.buttons.containing(.staticText, identifier: "布局回归 CV").firstMatch.tap()
            XCTAssertTrue(app.staticTexts["最终回答始终可见"].waitForExistence(timeout: 10))
            XCTAssertEqual(app.staticTexts["可选思考摘要"].exists, all)
            XCTAssertEqual(app.staticTexts["可选中间进展"].exists, all)
            XCTAssertEqual(app.buttons["查看本轮 Token 使用量"].exists, all)
            snapshot(all ? "active-details-full" : "active-details-quiet")
            app.terminate()
        }
    }
    @discardableResult
    private func previewFixture(_ options: [String: Any]? = nil) -> [String: Any] {
        let finished = expectation(description: "fixture control")
        var request = URLRequest(url: URL(string: "http://127.0.0.1:18089/fixture-control")!)
        request.timeoutInterval = 5
        if let options { request.httpMethod = "POST"; request.httpBody = try! JSONSerialization.data(withJSONObject: options) }
        var value: [String: Any] = [:]
        URLSession.shared.dataTask(with: request) { data, _, error in
            XCTAssertNil(error)
            if let data { value = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:] }
            finished.fulfill()
        }.resume()
        wait(for: [finished], timeout: 7)
        return value
    }
    func testLiveHistoryUpdatesChildAndParentFromDisk() {
        continueAfterFailure = false
        previewFixture(["history": "reset"])
        let app = XCUIApplication()
        app.launchArguments = ["--ui-live-history", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let parent = app.buttons.containing(.staticText, identifier: "优化离线地图").firstMatch
        XCTAssertTrue(parent.waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["断点续传"].exists)
        parent.tap()
        let summary = app.buttons["subagent-summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        XCTAssertTrue(summary.label.contains("1 运行中") && summary.label.contains("2 已完成") && summary.label.contains("1 失败"))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "收藏的路线保存在本机")).firstMatch.waitForExistence(timeout: 5))
        snapshot("live-parent")
        summary.tap()
        let id = "10000000-0000-4000-8000-000000000001"
        let agent = app.buttons["subagent-row-" + id]
        let status = app.staticTexts["subagent-status-" + id]
        XCTAssertTrue(agent.waitForExistence(timeout: 5))
        XCTAssertEqual(status.label, "运行中")
        snapshot("live-directory")
        agent.tap()
        let progress = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "正在模拟网络中断")).firstMatch
        XCTAssertTrue(progress.waitForExistence(timeout: 6))
        let command = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "npm test")).firstMatch
        XCTAssertTrue(command.exists)
        XCTAssertFalse(app.textViews["message-input"].isHittable)
        snapshot("live-child")
        previewFixture(["history": "complete"])
        let result = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "只下载缺失的地图切片")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 3), "The open child should update before the four-second polling fallback")
        XCTAssertFalse(app.textViews["message-input"].isHittable)
        snapshot("live-child-complete")
        let process = app.buttons["process-toggle-map"]
        XCTAssertTrue(process.waitForExistence(timeout: 5))
        process.tap()
        XCTAssertTrue(progress.waitForExistence(timeout: 5))
        XCTAssertTrue(command.exists)
        XCTAssertFalse(app.buttons["滚动到最新消息"].exists)
        snapshot("live-child-expanded")
        previewFixture(["history": "late-command"])
        let verify = app.buttons["execution-toggle-verify"]
        XCTAssertTrue(verify.waitForExistence(timeout: 4), "Open activity should pick up a late tool record")
        XCTAssertTrue(progress.exists && command.exists && result.exists)
        let fullCommand = app.staticTexts["cat Tests/OfflineMap.log"]
        XCTAssertFalse(fullCommand.exists)
        verify.tap()
        XCTAssertTrue(fullCommand.waitForExistence(timeout: 4))
        snapshot("live-child-command")
        verify.tap()
        XCTAssertTrue(fullCommand.waitForNonExistence(timeout: 4))
        let close = app.buttons.matching(identifier: "subagents-close").allElementsBoundByIndex.first { $0.isHittable }
        XCTAssertNotNil(close)
        close?.tap()
        XCTAssertTrue(app.textViews["message-input"].waitForExistence(timeout: 5))
        XCTAssertTrue(summary.label.contains("3 已完成") && !summary.label.contains("运行中"))
        summary.tap()
        XCTAssertTrue(agent.waitForExistence(timeout: 5))
        XCTAssertEqual(status.label, "已完成")
        previewFixture(["history": "restart"])
        let running = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "运行中"), object: status)
        wait(for: [running], timeout: 3)
        agent.tap()
        let latest = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "再测一次切换网络")).firstMatch
        XCTAssertTrue(latest.waitForExistence(timeout: 5))
    }

    func testLostQueueResponseCanRetryOrCancelWithoutDuplicateDelivery() {
        continueAfterFailure = false
        for cancel in [false, true] {
            previewFixture(["reset": true, "dropQueueReplies": true])
            let app = XCUIApplication()
            app.launchArguments = ["--ui-fixture", "--ui-queue-fixture", "-AppleLanguages", "(zh-Hans)"]
            app.launch()
            XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
            app.buttons["展开CV"].tap()
            app.buttons.containing(.staticText, identifier: "布局回归 CV").firstMatch.tap()
            let input = app.textViews["message-input"]
            XCTAssertTrue(input.waitForExistence(timeout: 10)); input.tap(); input.typeText("lost-response")
            app.buttons["等待发送"].tap()
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "尚未确认入队")).firstMatch.waitForExistence(timeout: 10))
            XCTAssertEqual((previewFixture()["items"] as? [[String: Any]])?.count, 1)
            let menu = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "queue-actions-")).firstMatch
            if cancel {
                menu.tap(); app.buttons["取消入队"].tap()
                XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "尚未确认取消")).firstMatch.waitForExistence(timeout: 10))
            }
            previewFixture(["dropQueueReplies": false])
            menu.tap(); app.buttons[cancel ? "取消入队" : "重试入队"].tap()
            let state = NSPredicate { _, _ in
                let items = self.previewFixture()["items"] as? [[String: Any]] ?? []
                return items.count == 1 && items[0]["status"] as? String == (cancel ? "cancelled" : "pending")
            }
            // Server state is already durable; allow UI response to settle independently.
            XCTAssertTrue(state.evaluate(with: nil))
            if cancel {
                let removed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.staticTexts["lost-response"])
                wait(for: [removed], timeout: 5)
            } else { XCTAssertTrue(app.staticTexts["排队中"].waitForExistence(timeout: 5)) }
            snapshot(cancel ? "lost-cancel-response-recovered" : "lost-enqueue-response-recovered")
            app.terminate()
        }
    }
    func testSlowFirstEnqueueKeepsTapOrder() {
        continueAfterFailure = false
        previewFixture(["reset": true, "delayFirstEnqueue": true])
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-queue-fixture", "-AppleLanguages", "(zh-Hans)"]
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        app.buttons.containing(.staticText, identifier: "布局回归 CV").firstMatch.tap()
        let input = app.textViews["message-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        for text in ["first", "second"] { input.tap(); input.typeText(text); app.buttons["等待发送"].tap() }
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.staticTexts.matching(identifier: "排队中").count == 2 }, object: nil)
        wait(for: [settled], timeout: 10)
        XCTAssertEqual((previewFixture()["items"] as? [[String: Any]])?.compactMap { ($0["body"] as? [String: Any])?["message"] as? String }, ["first", "second"])
        snapshot("slow-first-enqueue-keeps-order")
    }
    func testPreviewFailureRetryAndHTMLIsolation() {
        continueAfterFailure = false
        previewFixture(["reset": true, "failHTMLResource": true])
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-preview-fixture", "-AppleLanguages", "(zh-Hans)"]
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        app.buttons.containing(.staticText, identifier: "布局回归 CV").firstMatch.tap()
        let processImage = app.buttons["过程图片"]
        XCTAssertTrue(processImage.waitForExistence(timeout: 10)); processImage.tap()
        XCTAssertTrue(app.navigationBars["picture.png"].waitForExistence(timeout: 10))
        app.buttons["完成"].firstMatch.tap()
        app.links["查看实际界面截图"].tap()
        XCTAssertTrue(app.links["预览失败后重试"].waitForExistence(timeout: 10)); app.links["预览失败后重试"].tap()
        XCTAssertTrue(app.staticTexts["无法预览文件"].waitForExistence(timeout: 10))
        snapshot("preview-request-failure")
        app.buttons["重试"].tap()
        XCTAssertTrue(app.webViews.staticTexts["重试预览成功"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.webViews.staticTexts["尚未执行脚本"].exists)
        app.switches["交互脚本"].tap()
        XCTAssertTrue(app.webViews.staticTexts["网络已隔离"].waitForExistence(timeout: 10))
        XCTAssertEqual(previewFixture()["forbiddenRequests"] as? Int, 0)
        snapshot("html-scripts-with-network-blocked")
    }
    func testQueuedMessagesStaySeparateAfterRelaunch() {
        continueAfterFailure = false
        previewFixture(["reset": true])
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-queue-fixture", "-AppleLanguages", "(zh-Hans)"]
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        app.buttons.containing(.staticText, identifier: "布局回归 CV").firstMatch.tap()
        let input = app.textViews["message-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        let token = String(UUID().uuidString.prefix(6))
        for index in 1...3 {
            input.tap(); input.typeText("queue-\(token)-\(index)")
            app.buttons["等待发送"].tap()
            XCTAssertTrue(app.staticTexts["queue-\(token)-\(index)"].waitForExistence(timeout: 5))
        }
        snapshot("three-independent-queued-messages")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "无法同步队列")).firstMatch.exists)
        app.terminate(); app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        app.buttons.containing(.staticText, identifier: "布局回归 CV").firstMatch.tap()
        XCTAssertTrue(app.staticTexts["queue-\(token)-3"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "queue-\(token)-1", "queue-\(token)-2")).firstMatch.exists)
        snapshot("queue-restored-after-relaunch")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "无法同步队列")).firstMatch.exists)
    }
    func testFilePreviewAndPlanMode() {
        continueAfterFailure = false
        previewFixture(["reset": true])
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-preview-fixture", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        app.buttons.containing(.staticText, identifier: "布局回归 CV").firstMatch.tap()
        let link = app.links["查看实际界面截图"]
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        link.tap()
        XCTAssertTrue(app.staticTexts["这是内置 Markdown 文档。"].waitForExistence(timeout: 10))
        snapshot("rendered-markdown-preview")
        app.buttons["预览图片"].tap()
        XCTAssertTrue(app.navigationBars["picture.png"].waitForExistence(timeout: 10))
        snapshot("image-preview")
        app.buttons["完成"].firstMatch.tap()
        app.links["打开 HTML"].tap()
        XCTAssertTrue(app.webViews.staticTexts["HTML 预览成功"].waitForExistence(timeout: 10))
        app.switches["交互脚本"].tap()
        XCTAssertTrue(app.webViews.buttons["测试交互"].waitForExistence(timeout: 10))
        app.webViews.buttons["测试交互"].tap()
        XCTAssertTrue(app.webViews.staticTexts["交互成功"].waitForExistence(timeout: 5))
        snapshot("html-preview")
        app.buttons["完成"].firstMatch.tap()
        app.links["播放 GIF"].tap()
        XCTAssertTrue(app.buttons["暂停"].waitForExistence(timeout: 10))
        var frames = Set<String>()
        for _ in 0..<8 {
            let screenshot = app.webViews.firstMatch.screenshot()
            var pixel = [UInt8](repeating: 0, count: 4)
            if let sample = screenshot.image.cgImage?.cropping(to: CGRect(x: 20, y: 20, width: 1, height: 1)) {
                pixel.withUnsafeMutableBytes { bytes in
                    let context = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                    context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                }
                if abs(Int(pixel[0]) - 18) < 12 && abs(Int(pixel[2]) - 84) < 12 { frames.insert("A") }
                if abs(Int(pixel[0]) - 55) < 12 && abs(Int(pixel[2]) - 148) < 12 { frames.insert("B") }
            }
            let attachment = XCTAttachment(screenshot: screenshot)
            attachment.name = "gif-animation-frame-\(frames.count)"; attachment.lifetime = .keepAlways; add(attachment)
            if frames.count > 1 { break }
            Thread.sleep(forTimeInterval: 0.17)
        }
        XCTAssertEqual(frames, ["A", "B"], "Both GIF frame colors must render, not just a loading transition")
        app.buttons["暂停"].tap()
        XCTAssertTrue(app.buttons["播放"].exists)
        snapshot("gif-preview")
        app.buttons["完成"].firstMatch.tap()
        app.links["打开 PPT"].tap()
        XCTAssertTrue(app.navigationBars["slides.pptx"].waitForExistence(timeout: 10))
        let slide = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Cloudex PPT Preview")).firstMatch
        XCTAssertTrue(slide.waitForExistence(timeout: 15))
        snapshot("ppt-preview")
        app.buttons["完成"].firstMatch.tap()
        app.buttons["完成"].firstMatch.tap()
        let model = app.buttons["切换模型和推理强度"]
        XCTAssertTrue(model.exists); model.tap()
        let plan = app.buttons["计划模式"]
        XCTAssertTrue(plan.waitForExistence(timeout: 5)); plan.tap()
        XCTAssertTrue(app.buttons["按此计划执行"].waitForExistence(timeout: 5))
        snapshot("plan-mode-menu")
        app.buttons["按此计划执行"].tap()
        XCTAssertTrue((app.textViews["message-input"].value as? String)?.contains("请按刚才确认的计划开始执行") == true)
        XCTAssertFalse(app.buttons["按此计划执行"].exists)
    }
    func testFirstConnectionOffersPairingBeforeSearch() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-first-connection", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.buttons["扫描服务器二维码"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["手动添加服务器"].isHittable)
        XCTAssertFalse(app.buttons["new-conversation-menu"].exists)
        snapshot("first-connection")
        app.buttons["复制命令"].tap()
        XCTAssertTrue(app.buttons["已复制"].waitForExistence(timeout: 2))
        app.buttons["手动添加服务器"].tap()
        XCTAssertTrue(app.secureTextFields["访问令牌"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["保存"].isEnabled)
        app.buttons["取消"].tap()
        XCTAssertTrue(app.buttons["扫描服务器二维码"].waitForExistence(timeout: 5))
    }

    func testWorkspaceShortcutsAndServerForm() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-workspace-fixture", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.buttons["展开Cloudex"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["待处理"].exists)
        XCTAssertTrue(app.staticTexts["运行中"].exists)
        XCTAssertTrue(app.buttons["new-conversation-menu"].isHittable)
        snapshot("workspace-light")
        app.buttons["打开设置"].tap()
        app.buttons["新建服务器"].tap()
        XCTAssertTrue(app.secureTextFields["访问令牌"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["保存"].isEnabled)
        snapshot("workspace-new-server")
        app.buttons["取消"].tap()
        app.buttons["完成"].tap()
        app.buttons.containing(.staticText, identifier: "断线后恢复对话").firstMatch.tap()
        XCTAssertTrue(app.textViews["message-input"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "草稿会留在输入框")).firstMatch.waitForExistence(timeout: 5))
        snapshot("workspace-chat-light")
        if UIDevice.current.userInterfaceIdiom == .pad {
            let toggle = app.buttons["workspace-sidebar-toggle"]
            XCTAssertTrue(toggle.waitForExistence(timeout: 5))
            toggle.tap()
            XCTAssertTrue(app.buttons["展开Cloudex"].waitForNonExistence(timeout: 5))
            XCTAssertTrue(app.textViews["message-input"].isHittable)
            snapshot("workspace-ipad-focused")
            toggle.tap()
            XCTAssertTrue(app.buttons["展开Cloudex"].waitForExistence(timeout: 5))
        }
        app.terminate()
        app.launchArguments.append("--ui-dark-fixture")
        app.launch()
        XCTAssertTrue(app.buttons["展开Cloudex"].waitForExistence(timeout: 10))
        snapshot("workspace-dark")
        app.buttons["展开Cloudex"].tap()
        XCTAssertTrue(app.buttons["折叠Cloudex"].exists)
        app.buttons.containing(.staticText, identifier: "优化长对话的滚动手感").firstMatch.tap()
        XCTAssertTrue(app.textViews["message-input"].waitForExistence(timeout: 5))
        snapshot("workspace-chat-dark")
    }

    func testHumanReviewShowsScopeWithoutSessionChoice() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-workspace-fixture", "--ui-human-review",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let pending = app.buttons.containing(.staticText, identifier: "更新离线地图资源").firstMatch
        XCTAssertTrue(pending.waitForExistence(timeout: 10))
        pending.tap()
        XCTAssertTrue(app.staticTexts["此操作需单独确认"].waitForExistence(timeout: 8))
        let permissions = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@ AND label CONTAINS %@",
            "访问网络", "/ui/City Atlas/Maps", "**/.env")).firstMatch
        XCTAssertTrue(permissions.isHittable)
        XCTAssertTrue(app.buttons["仅允许本次"].isHittable)
        XCTAssertTrue(app.buttons["禁止"].isHittable)
        XCTAssertTrue(app.buttons["取消任务"].isHittable)
        XCTAssertFalse(app.buttons["本会话允许"].exists)
        snapshot("workspace-human-review")
    }

    func testWorkspacePendingSearchAndNewConversation() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-workspace-fixture", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let atlas = app.buttons["展开City Atlas"]
        XCTAssertTrue(atlas.waitForExistence(timeout: 10))
        XCTAssertTrue((atlas.value as? String)?.contains("1 待处理") == true)
        let pending = app.buttons.containing(.staticText, identifier: "更新离线地图资源").firstMatch
        let active = app.buttons.containing(.staticText, identifier: "断线后恢复对话").firstMatch
        XCTAssertLessThan(pending.frame.minY, active.frame.minY)
        pending.tap()
        XCTAssertTrue(app.staticTexts["需要下载最新路网，更新离线地图。"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["允许"].isHittable)
        XCTAssertTrue(app.buttons["禁止"].isHittable)
        XCTAssertFalse(app.staticTexts["正在回复"].exists)
        snapshot("workspace-approval")
        if UIDevice.current.userInterfaceIdiom != .pad {
            app.navigationBars.buttons.firstMatch.tap()
        }
        let all = app.buttons["recent-toggle"]
        XCTAssertTrue(all.waitForExistence(timeout: 5))
        all.tap()
        XCTAssertTrue(app.staticTexts["优化长对话的滚动手感"].waitForExistence(timeout: 5))
        all.tap()
        XCTAssertTrue(atlas.waitForExistence(timeout: 5))
        let search = app.textFields["搜索对话"]
        search.tap()
        search.typeText("GPX")
        XCTAssertTrue(app.staticTexts["把步行路线导出为 GPX"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["折叠City Atlas"].exists)
        snapshot("workspace-search")
        app.buttons["退出搜索"].tap()
        app.buttons["new-conversation-menu"].tap()
        XCTAssertTrue(app.buttons["Notes"].waitForExistence(timeout: 5))
        app.buttons["Notes"].tap()
        XCTAssertTrue(app.textViews["message-input"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars.staticTexts["Notes"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["允许"].exists)
        XCTAssertFalse(app.buttons["禁止"].exists)
        XCTAssertFalse(app.staticTexts["npm run maps:update"].exists)
        snapshot("workspace-new-conversation")
    }

    func testWorkspaceAccessibleEnglish() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-workspace-fixture", "-AppleLanguages", "(en)",
                               "-AppleLocale", "en_US", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityM"]
        app.launch()
        XCTAssertTrue(app.buttons["recent-toggle"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["new-conversation-menu"].isHittable)
        snapshot("workspace-accessible-en")
        app.buttons.containing(.staticText, identifier: "断线后恢复对话").firstMatch.tap()
        XCTAssertTrue(app.textViews["message-input"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.textViews["message-input"].isHittable)
        let question = app.descendants(matching: .any)["message-workspace-user"].firstMatch
        XCTAssertTrue(question.waitForExistence(timeout: 5))
        snapshot("workspace-chat-accessible-en")
        XCTAssertGreaterThanOrEqual(question.frame.minY + 1, app.collectionViews["chat-history"].frame.minY,
                                    "The short opening question should remain visible at larger text sizes")
    }

    func testGlassAppearanceInLightAndDark() {
        continueAfterFailure = false
        for dark in [false, true] {
            let app = XCUIApplication()
            app.launchArguments = ["--ui-fixture", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
            if dark { app.launchArguments.append("--ui-dark-fixture") }
            app.launch()
            XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
            let mode = dark ? "dark" : "light"
            snapshot("glass-\(mode)-home-collapsed")
            app.buttons["展开CV"].tap()
            snapshot("glass-\(mode)-home-expanded")
            app.buttons["打开设置"].tap()
            XCTAssertTrue(app.staticTexts["扫描服务器二维码"].waitForExistence(timeout: 5))
            snapshot("glass-\(mode)-settings")
            app.buttons["完成"].tap()
            app.buttons.containing(.staticText, identifier: "布局回归 CV").firstMatch.tap()
            let chat = app.collectionViews["chat-history"]
            XCTAssertTrue(chat.waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons["发送消息"].exists)
            snapshot("glass-\(mode)-conversation")
            XCTAssertTrue(chat.staticTexts.allElementsBoundByIndex.contains { $0.isHittable })
            app.terminate()
        }
    }

    func testProcessPositionSurvivesLoadingFailureAndExpansion() {
        verifyProcessPosition(empty: false)
    }

    func testEmptyProcessDetailsKeepTheirHeader() {
        verifyProcessPosition(empty: true)
    }

    private func verifyProcessPosition(empty: Bool) {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-process-fixture", "--ui-all-details", "-AppleLanguages", "(zh-Hans)"]
        if empty { app.launchArguments.append("--ui-process-empty-fixture") }
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        app.buttons.containing(.staticText, identifier: "布局回归 CV").firstMatch.tap()
        let process = app.buttons["process-toggle-ui-turn-5"]
        XCTAssertTrue(process.waitForExistence(timeout: 10))
        let answer = app.descendants(matching: .any)["message-ui-answer-5"].firstMatch
        XCTAssertLessThan(process.frame.minY, answer.frame.minY)
        process.tap()
        let retry = app.buttons["retry-process-details"]
        XCTAssertTrue(retry.waitForExistence(timeout: 5))
        XCTAssertEqual(retry.label, "过程详情加载失败，点击重试")
        XCTAssertTrue(retry.isHittable)
        XCTAssertTrue(process.isHittable, "Failed load must not remove the header")
        let y = process.frame.minY
        if empty { retry.tap() } else { process.tap() }
        XCTAssertTrue(app.staticTexts[empty ? "暂无过程详情" : "过程详情加载成功"].waitForExistence(timeout: 5))
        XCTAssertTrue(process.isHittable)
        XCTAssertEqual(process.frame.minY, y, accuracy: 10, "Loading details must not move the process header")
        snapshot(empty ? "empty-process-header-retained" : "process-order-after-load")
    }

    func testFastScrollingNeverNeedsARecoveryGesture() {
        let app = scrollingApp(extraArguments: ["--ui-uneven-fixture"])
        app.buttons["展开CV"].tap()
        app.buttons.containing(.staticText, identifier: "滚动回归 0").firstMatch.tap()
        let chat = app.collectionViews["chat-history"]
        XCTAssertTrue(chat.waitForExistence(timeout: 10))
        for index in 0..<12 {
            if index % 4 < 2 { chat.swipeDown(velocity: .fast) } else { chat.swipeUp(velocity: .fast) }
            // Check BEFORE any recovery gesture; a blank viewport is a failure.
            snapshot("immediate-scroll-\(index)")
            XCTAssertTrue(chat.staticTexts.allElementsBoundByIndex.contains { $0.isHittable && !$0.label.isEmpty })
            XCTAssertTrue(app.navigationBars.firstMatch.isHittable)
            XCTAssertTrue(app.descendants(matching: .any)["message-input"].firstMatch.isHittable)
        }
    }

    func testInterruptedSendSurvivesNavigationWithoutAutomaticRetry() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-workspace-fixture", "--ui-interrupted-send",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let input = app.textViews["message-input"]
        let review = app.buttons["review-interrupted-send"]
        func newConversation(in project: String) {
            XCTAssertTrue(app.buttons["new-conversation-menu"].waitForExistence(timeout: 8))
            app.buttons["new-conversation-menu"].tap()
            XCTAssertTrue(app.buttons[project].waitForExistence(timeout: 5))
            app.buttons[project].tap()
            XCTAssertTrue(input.waitForExistence(timeout: 5))
        }
        newConversation(in: "Notes")
        input.tap()
        input.typeText("check delivery")
        app.buttons["发送消息"].tap()
        XCTAssertTrue(review.waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        newConversation(in: "City Atlas")
        XCTAssertFalse(review.exists)
        app.navigationBars.buttons.firstMatch.tap()
        newConversation(in: "Notes")
        XCTAssertTrue(review.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["发送结果待确认"].exists)
        XCTAssertNotEqual(input.value as? String, "check delivery")
        snapshot("send-unconfirmed")
        review.tap()
        app.buttons["恢复到输入框核对"].tap()
        XCTAssertTrue(review.waitForNonExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, "check delivery")
        XCTAssertTrue(app.buttons["发送消息"].isEnabled)
    }

    func testConversationCacheSurvivesReopenAndStaleSnapshots() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-cache-regression", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.buttons["展开缓存回归通过"].waitForExistence(timeout: 20))
    }

    func testLoadingOlderMarkdownKeepsReadingPosition() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-pagination-fixture", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        app.buttons.containing(.staticText, identifier: "布局回归 CV").firstMatch.tap()
        let chat = app.collectionViews["chat-history"]
        let first = app.staticTexts["检查第 1 轮消息"]
        for _ in 0..<8 {
            if first.isHittable { break }
            chat.swipeDown(velocity: .slow)
        }
        XCTAssertTrue(first.isHittable)
        let before = first.frame.minY
        // Wait for the existing page's loading state to settle without another gesture.
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !first.isHittable || abs(first.frame.minY - before) > 80
        }, object: nil)
        moved.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 2), .completed)
        chat.swipeDown(velocity: .slow)
        let older = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "更早的历史")).firstMatch
        XCTAssertTrue(older.waitForExistence(timeout: 5))
        snapshot("older-markdown-page")
    }

    func testSwitchingDuringStreamDoesNotLeakIntoEmptyConversation() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-stream-fixture", "--ui-empty-second-fixture", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        app.buttons.containing(.staticText, identifier: "布局回归 CV").firstMatch.tap()
        app.buttons["模拟连续回复"].tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.buttons["展开Calcu"].tap()
        app.buttons.containing(.staticText, identifier: "布局回归 Calcu").firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "message-input").firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.collectionViews["chat-history"].isHittable, "An empty conversation must finish initial positioning")
        let stale = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "流式输出：")).firstMatch
        let leaked = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true"), object: stale)
        leaked.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [leaked], timeout: 6), .completed)
        snapshot("empty-conversation-after-stream-switch")
    }

    func testContinuousStreamingPublishesBeforeCompletion() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-stream-fixture", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        app.buttons.containing(.staticText, identifier: "布局回归 CV").firstMatch.tap()
        app.buttons["模拟连续回复"].tap()
        let partial = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@ AND NOT label CONTAINS %@", "流式输出：文", "终态已到达")).firstMatch
        XCTAssertTrue(partial.waitForExistence(timeout: 3), "Continuous 10 ms deltas must publish before the stream ends")
        XCTAssertTrue(app.buttons["流式进行中"].exists)
        let terminal = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "终态已到达")).firstMatch
        XCTAssertTrue(terminal.waitForExistence(timeout: 10))
        snapshot("streaming-final-markdown")
    }

    func testBottomRemainsVisibleAfterRepeatedFlicks() {
        let app = scrollingApp(extraArguments: ["--ui-uneven-fixture"])
        app.buttons["展开CV"].tap()
        app.buttons.containing(.staticText, identifier: "滚动回归 0").firstMatch.tap()
        let chat = app.collectionViews["chat-history"]
        let last = app.staticTexts["这是实际的最后一条回复。"]
        XCTAssertTrue(last.waitForExistence(timeout: 10))
        for iteration in 0..<3 {
            chat.swipeDown(velocity: .fast)
            chat.swipeDown(velocity: .fast)
            let latest = app.buttons["滚动到最新消息"]
            XCTAssertTrue(latest.waitForExistence(timeout: 5))
            latest.tap()
            for _ in 0..<3 { chat.swipeUp(velocity: .fast) }
            snapshot("bottom-after-flicks-\(iteration)")
            XCTAssertTrue(last.isHittable, "The last reply must remain visible at the bottom")
            XCTAssertLessThan(chat.frame.maxY - last.frame.maxY, 100, "No empty viewport below the final reply")
        }
    }

    func testScrollToLatestAfterBrowsing() {
        let app = scrollingApp()
        app.buttons["展开CV"].tap()
        app.buttons.containing(.staticText, identifier: "滚动回归 0").firstMatch.tap()
        let chat = app.collectionViews["chat-history"]
        XCTAssertTrue(chat.waitForExistence(timeout: 10))
        let latestCode = app.staticTexts["let count = 35\nprint(count)"]
        XCTAssertTrue(latestCode.waitForExistence(timeout: 5))
        chat.swipeDown(velocity: .fast)
        chat.swipeDown(velocity: .fast)
        XCTAssertFalse(latestCode.isHittable)
        let latest = app.buttons["滚动到最新消息"]
        XCTAssertTrue(latest.waitForExistence(timeout: 5))
        latest.tap()
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: latestCode)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 5), .completed)
        snapshot("markdown-after-scroll-to-latest")
    }

    func testHomeScrollPerformance() {
        let app = scrollingApp()
        app.buttons["展开CV"].tap()
        let list = app.collectionViews.firstMatch
        XCTAssertTrue(list.exists)
        measureScrolling(app, element: list)
    }

    func testConversationScrollPerformance() {
        let app = scrollingApp()
        app.buttons["展开CV"].tap()
        app.buttons.containing(.staticText, identifier: "滚动回归 0").firstMatch.tap()
        let chat = app.collectionViews["chat-history"]
        XCTAssertTrue(chat.waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "message-input").firstMatch.waitForExistence(timeout: 10))
        measureScrolling(app, element: chat)
    }

    private func scrollingApp(extraArguments: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-scroll-fixture", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchArguments += extraArguments
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        return app
    }

    private func measureScrolling(_ app: XCUIApplication, element: XCUIElement) {
        let options = XCTMeasureOptions()
        options.iterationCount = 3
        measure(metrics: [XCTOSSignpostMetric.scrollDecelerationMetric, XCTCPUMetric(application: app)], options: options) {
            element.swipeUp(velocity: .fast)
            element.swipeUp(velocity: .fast)
            element.swipeDown(velocity: .fast)
            element.swipeDown(velocity: .fast)
        }
    }

    func testComposerAndProjectLayout() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let project = app.buttons["展开CV"]
        XCTAssertTrue(project.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["展开Calcu"].exists)
        snapshot("home-collapsed")
        project.tap()
        XCTAssertTrue(app.buttons["折叠CV"].exists)
        snapshot("home-expanded")
        app.buttons.containing(.staticText, identifier: "布局回归 CV").firstMatch.tap()

        let input = app.descendants(matching: .any).matching(identifier: "message-input").firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        let attachment = app.buttons["添加附件"]
        let voice = app.buttons["开始语音输入"]
        let model = app.buttons["切换模型和推理强度"]
        XCTAssertEqual(attachment.frame.midY, voice.frame.midY, accuracy: 3)
        XCTAssertEqual(attachment.frame.midY, model.frame.midY, accuracy: 3)
        XCTAssertLessThan(attachment.frame.maxY, input.frame.minY + 2)
        XCTAssertLessThanOrEqual(app.collectionViews["chat-history"].frame.maxY, attachment.frame.minY)
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "attachment-thumbnail").firstMatch.exists)
        snapshot("chat-attachment")

        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        let longText = String(repeating: "Long input stays within five lines.\n", count: 12)
        input.typeText(longText)
        XCTAssertEqual(input.value as? String, longText)
        snapshot("chat-long-input-before-geometry-check")
        XCTAssertLessThan(input.frame.height, 170)
        XCTAssertLessThanOrEqual(input.frame.maxY, app.keyboards.firstMatch.frame.minY + 2)
        XCTAssertLessThan(attachment.frame.maxY, input.frame.minY + 2)
        XCTAssertLessThanOrEqual(app.collectionViews["chat-history"].frame.maxY, attachment.frame.minY)
        snapshot("chat-long-input-keyboard")

        let chat = app.collectionViews["chat-history"]
        print("UI_GEOMETRY chat=\(chat.frame) input=\(input.frame) toolbar=\(attachment.frame) app=\(app.frame)")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)))
        snapshot("chat-after-keyboard-drag")
        let disappeared = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.keyboards.firstMatch)
        XCTAssertEqual(XCTWaiter.wait(for: [disappeared], timeout: 5), .completed)
        XCTAssertLessThan(input.frame.height, 170)
        snapshot("chat-long-input-dismissed")
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(input.frame.maxY, app.keyboards.firstMatch.frame.minY + 2)
        snapshot("chat-long-input-refocused")
    }

    private func snapshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testAdvertisedModelEffortsAndTurnSpeed() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-model-fixture", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        app.buttons.containing(.staticText, identifier: "布局回归 CV").firstMatch.tap()
        let menu = app.buttons["切换模型和推理强度"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        XCTAssertTrue((menu.value as? String)?.contains("跟随会话") == true)
        menu.tap()
        app.buttons["推理强度"].tap()
        XCTAssertTrue(app.buttons["极限"].exists)
        app.buttons["持续"].tap()
        menu.tap()
        app.buttons["响应速度"].tap()
        XCTAssertTrue(app.buttons["标准"].exists && app.buttons["跟随会话"].exists)
        snapshot("model-speed-choices")
        app.buttons["优先加速（可能额外收费）"].tap()
        XCTAssertTrue((menu.value as? String)?.contains("持续 · 优先加速") == true)
        menu.tap()
        app.buttons["模型"].tap()
        app.buttons["GPT-6-Sol"].tap()
        XCTAssertEqual(menu.value as? String, "6-Sol · 中")
        menu.tap()
        XCTAssertTrue(app.buttons["推理强度"].exists)
        XCTAssertFalse(app.buttons["响应速度"].exists)
    }
}

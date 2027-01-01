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
        returnToConversationList(in: app)
        XCTAssertTrue(conversationRow("布局回归 CV", in: app).waitForExistence(timeout: 5))
        conversationRow("布局回归 CV", in: app).tap()
        XCTAssertTrue(app.staticTexts["检查第 6 轮消息"].waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "unfinished parent draft")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "attachment-thumbnail").firstMatch.exists)
    }

    func testSentMessageEditorKeepsLiteralPathsOutOfAttachments() {
        let app = sentMessageEditingApp(extraArguments: ["--ui-edit-markdown"])
        app.buttons["edit-message-ui-user-5"].tap()
        let editor = app.textViews["sent-message-edit-input"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        let source = "## 示例: /tmp/demo.png\n\n    keep the indentation"
        XCTAssertEqual(editor.value as? String, source)
        XCTAssertFalse(app.buttons["sent-message-edit-remove-attachment"].exists)
        editor.typeText("!")
        XCTAssertEqual(editor.value as? String, source + "!")
        app.buttons["sent-message-edit-send"].tap()
        let reply = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "保留附件：0")).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts[source + "!"].exists)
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
        let source = app.buttons["open-source-conversation"]
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        snapshot("workspace-return-source")
        source.tap()
        XCTAssertTrue(app.staticTexts["检查第 6 轮消息"].waitForExistence(timeout: 5))
        XCTAssertFalse(source.exists)
        XCTAssertTrue(app.buttons["edit-message-ui-user-5"].isHittable)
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

    private func conversationRow(_ title: String, in app: XCUIApplication) -> XCUIElement {
        // The iPad navigation title and the return-to-source banner also contain conversation titles.
        let buttons = UIDevice.current.userInterfaceIdiom == .pad ? app.collectionViews.buttons : app.buttons
        return buttons.containing(.staticText, identifier: title).firstMatch
    }

    private func returnToConversationList(in app: XCUIApplication) {
        // The first button hides the sidebar in a split view, but goes back in compact layouts.
        if UIDevice.current.userInterfaceIdiom == .pad, app.buttons["workspace-sidebar-toggle"].exists { return }
        app.navigationBars.buttons.firstMatch.tap()
    }

    private func sentMessageEditingApp(extraArguments: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-edit-message-fixture", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"] + extraArguments
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        conversationRow("布局回归 CV", in: app).tap()
        XCTAssertTrue(app.buttons["edit-message-ui-user-5"].waitForExistence(timeout: 10))
        return app
    }

    private func replaceText(_ element: XCUIElement, with text: String) {
        element.tap()
        let current = element.value as? String ?? ""
        element.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count) + text)
        XCTAssertEqual(element.value as? String ?? "", text)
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
        conversationRow("布局回归 CV", in: app).tap()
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

    private func selectSubagentFilter(_ status: String, label: String, in app: XCUIApplication) {
        let filter = app.buttons["subagent-filter"]
        XCTAssertTrue(filter.waitForExistence(timeout: 5))
        filter.tap()
        let option = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label CONTAINS %@",
            "subagent-filter-" + status, label)).firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 5))
        option.tap()
        XCTAssertTrue(app.buttons["subagent-reset"].waitForExistence(timeout: 5))
    }

    func testSubagentShortcutsBalanceTheLastRow() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-subagents-fixture", "--ui-waiting-agent",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        conversationRow("布局回归 CV", in: app).tap()
        let summary = app.buttons["subagent-summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        summary.tap()
        let waiting = app.buttons["subagent-shortcut-waiting"]
        XCTAssertTrue(waiting.waitForExistence(timeout: 5))
        snapshot("subagents-five-states")
        for row in [["active", "waiting", "completed"], ["failed", "interrupted"]] {
            let buttons = row.map { app.buttons["subagent-shortcut-" + $0] }
            let first = buttons[0].frame
            XCTAssertEqual(first.minX - app.frame.minX, app.frame.maxX - buttons.last!.frame.maxX, accuracy: 1)
            for button in buttons {
                XCTAssertTrue(button.isHittable)
                XCTAssertEqual(button.frame.width, first.width, accuracy: 1)
                XCTAssertEqual(button.frame.midY, first.midY, accuracy: 1)
            }
        }
        app.buttons["subagent-shortcut-interrupted"].tap()
        XCTAssertTrue(app.buttons["subagent-row-ui-agent-stop"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["subagent-row-ui-agent-network"].exists)
        waiting.tap()
        XCTAssertTrue(app.buttons["subagent-row-ui-agent-network"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["subagent-row-ui-agent-stop"].exists)
        let singleLine = app.buttons["subagent-row-ui-agent-network"]
        let status = app.staticTexts["subagent-status-ui-agent-network"]
        XCTAssertEqual(status.frame.midY, singleLine.frame.midY, accuracy: 3)
        snapshot("subagents-waiting")
    }

    func testSubagentStatusShortcutsFilterTheWholeTreeAndReset() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-subagents-fixture", "--ui-dark-fixture",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        conversationRow("布局回归 CV", in: app).tap()
        let summary = app.buttons["subagent-summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        let margin = summary.frame.minX - app.frame.minX
        XCTAssertEqual(margin, app.frame.maxX - summary.frame.maxX, accuracy: 1)
        summary.tap()
        let done = app.buttons["subagent-shortcut-completed"]
        let failed = app.buttons["subagent-shortcut-failed"]
        let nested = app.buttons["subagent-row-ui-agent-nested"]
        let audit = app.buttons["subagent-row-ui-agent-audit"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        XCTAssertTrue(failed.isHittable)
        for button in [done, failed] {
            XCTAssertGreaterThanOrEqual(button.frame.height, 43.5)
            XCTAssertGreaterThanOrEqual(button.frame.width, 43.5)
        }
        XCTAssertEqual(done.frame.midY, failed.frame.midY, accuracy: 1)
        XCTAssertFalse(nested.exists)
        snapshot("subagents-shortcuts-dark")
        done.tap()
        XCTAssertTrue(nested.waitForExistence(timeout: 5))
        XCTAssertTrue(done.isSelected)
        XCTAssertFalse(audit.exists)
        failed.tap()
        XCTAssertTrue(audit.waitForExistence(timeout: 5))
        XCTAssertFalse(nested.exists)
        XCTAssertTrue(failed.isSelected)
        snapshot("subagents-shortcut-failed")
        failed.tap()
        XCTAssertTrue(app.buttons["subagent-reset"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(done.isHittable)
        XCTAssertFalse(failed.isSelected)
        XCTAssertTrue(app.buttons["subagent-row-ui-agent-research"].isHittable)
        XCTAssertFalse(nested.exists)
    }

    func testSubagentSearchAndCompletedFilterOpenNestedReadOnlyHistory() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-subagents-fixture", "--ui-all-details", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        conversationRow("布局回归 CV", in: app).tap()
        let input = app.textViews["message-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        input.typeText("keep this parent draft")
        app.buttons["subagent-summary"].tap()
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "subagent-row-"))
        let research = app.buttons["subagent-row-ui-agent-research"]
        let nested = app.buttons["subagent-row-ui-agent-nested"]
        XCTAssertTrue(research.waitForExistence(timeout: 5))
        XCTAssertFalse(nested.exists)

        let field = app.descendants(matching: .any).matching(identifier: "subagent-search").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("worker\n")
        XCTAssertTrue(nested.waitForExistence(timeout: 5), "A role search must include grandchildren")
        replaceText(field, with: "missing")
        field.typeText("\n")
        XCTAssertTrue(app.staticTexts["没有匹配的子智能体"].waitForExistence(timeout: 5))
        XCTAssertEqual(rows.count, 0)
        app.buttons["subagent-reset"].tap()
        XCTAssertTrue(app.buttons["subagent-reset"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(research.waitForExistence(timeout: 5))
        XCTAssertFalse(nested.exists)

        selectSubagentFilter("completed", label: "已完成 · 2", in: app)
        XCTAssertTrue(nested.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["subagent-row-ui-agent-review"].exists)
        XCTAssertEqual(rows.count, 2)
        let path = app.descendants(matching: .any).matching(identifier: "subagent-path-ui-agent-nested").firstMatch
        XCTAssertTrue(path.waitForExistence(timeout: 5))
        XCTAssertTrue(path.label.contains("探索"))
        snapshot("subagents-filter-completed-path")
        nested.tap()
        let result = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "子智能体活动过程：资料整理")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 8))
        XCTAssertFalse(input.isHittable)
        XCTAssertFalse(app.buttons["发送消息"].isHittable)
        XCTAssertFalse(app.buttons["edit-message-ui-agent-nested-user"].isHittable)
        let close = app.buttons.matching(identifier: "subagents-close").allElementsBoundByIndex.first { $0.isHittable }
        try XCTUnwrap(close).tap()
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertTrue(input.isHittable)
        XCTAssertEqual(input.value as? String, "keep this parent draft")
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
        conversationRow("布局回归 CV", in: app).tap()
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
        conversationRow("布局回归 CV", in: app).tap()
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
        conversationRow("布局回归 CV", in: app).tap()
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
            conversationRow("布局回归 CV", in: app).tap()
            XCTAssertTrue(app.staticTexts["最终回答始终可见"].waitForExistence(timeout: 10))
            XCTAssertEqual(app.staticTexts["可选思考摘要"].exists, all)
            XCTAssertEqual(app.staticTexts["可选中间进展"].exists, all)
            let usage = app.buttons["查看本轮 Token 使用量"]
            XCTAssertEqual(usage.exists, all)
            if all {
                let model = app.buttons["切换模型和推理强度"]
                let mode = app.buttons["切换执行模式"]
                if app.frame.width >= 402 {
                    XCTAssertEqual(model.frame.midY, mode.frame.midY, accuracy: 2)
                    XCTAssertEqual(usage.frame.midY, mode.frame.midY, accuracy: 2)
                }
                XCTAssertFalse(usage.frame.insetBy(dx: 0.5, dy: 0.5).intersects(mode.frame))
                XCTAssertLessThanOrEqual(usage.frame.maxX, app.frame.maxX - 16)
                XCTAssertTrue(usage.isHittable)
            }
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

    func testRemoteAccountChangeRetiresOldPagesAndKeepsDraftsOnResume() {
        continueAfterFailure = false
        previewFixture(["account": "east"])
        let app = XCUIApplication()
        defer { app.terminate(); previewFixture(["account": "off"]) }
        app.launchArguments = ["--ui-live-history", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["CLOUDEX_TEST_PROFILE_ID"] = UUID().uuidString
        app.launch()
        let east = conversationRow("查看东侧步道", in: app)
        let west = conversationRow("查看西侧步道", in: app)
        let first = app.staticTexts["东侧步道已开放。"]
        let second = app.staticTexts["西侧步道已开放。"]
        let composer = app.textViews["message-input"]
        XCTAssertTrue(east.waitForExistence(timeout: 10))
        east.tap()
        XCTAssertTrue(first.waitForExistence(timeout: 6))
        composer.tap()
        composer.typeText("east draft")

        // The same controller and phone profile now have a different directory.
        previewFixture(["account": "west"])
        XCTAssertTrue(west.waitForExistence(timeout: 8))
        XCTAssertFalse(first.exists || east.exists)
        west.tap()
        XCTAssertTrue(second.waitForExistence(timeout: 6))
        XCTAssertNotEqual(composer.value as? String, "east draft")
        composer.tap()
        composer.typeText("west draft")

        // Miss the upstream change entirely while the phone is asleep.
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5)
                      || app.state == .runningBackgroundSuspended)
        previewFixture(["account": "east", "threadOffline": true])
        app.activate()
        XCTAssertTrue(east.waitForExistence(timeout: 8))
        XCTAssertFalse(west.exists || second.exists)
        east.tap()
        // The old ID returned, but the controller hasn't confirmed the content.
        XCTAssertTrue(app.staticTexts["读取会话失败，请检查连接后重试"].waitForExistence(timeout: 6))
        XCTAssertFalse(first.exists || second.exists)
        XCTAssertEqual(composer.value as? String, "east draft")
        previewFixture(["threadOffline": false])
        app.buttons["重试"].firstMatch.tap()
        XCTAssertTrue(first.waitForExistence(timeout: 6))
        XCTAssertEqual(composer.value as? String, "east draft")
    }

    func testWidgetLinkOpensVerifiedParentAndRejectsModifiedURL() {
        continueAfterFailure = false
        previewFixture(["history": "reset"])
        let splitView = UIDevice.current.userInterfaceIdiom == .pad
        if splitView { previewFixture(["history": "directory"]) }
        defer { if splitView { previewFixture(["history": "reset"]) } }
        let app = XCUIApplication()
        app.launchArguments = ["--ui-live-history", "--ui-widget-tap", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["CLOUDEX_TEST_PROFILE_ID"] = UUID().uuidString
        app.launch()
        let parent = conversationRow("优化离线地图", in: app)
        XCTAssertTrue(parent.waitForExistence(timeout: 10))
        let summary = app.buttons["subagent-summary"]
        let link = "com.cloudex.native://task/B8EE9091-A59C-4B4F-940D-3F40A9DE657B"
        let otherReply = app.staticTexts["第 16 轮检查通过。"]
        if splitView {
            // Opening a URL can relaunch the app. Only an existing conversation
            // survives iPad selection restoration, so an empty composer is ambiguous.
            parent.tap()
            XCTAssertTrue(summary.waitForExistence(timeout: 6))
            conversationRow("地图发布记录", in: app).tap()
            XCTAssertTrue(summary.waitForNonExistence(timeout: 5))
            XCTAssertTrue(otherReply.isHittable)
            XCUIDevice.shared.press(.home)
        }
        app.open(URL(string: link + "?threadID=10000000-0000-4000-8000-000000000001")!)
        XCTAssertTrue(parent.waitForExistence(timeout: 4))
        XCTAssertFalse(summary.exists)
        if splitView { XCTAssertTrue(otherReply.isHittable) }
        snapshot("live-widget-modified-rejected")
        XCUIDevice.shared.press(.home)
        app.open(URL(string: link)!)
        XCTAssertTrue(summary.waitForExistence(timeout: 6))
        XCTAssertFalse(otherReply.exists)
        XCTAssertTrue(app.textViews["message-input"].exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "收藏的路线保存在本机")).firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["subagent-row-10000000-0000-4000-8000-000000000001"].exists)
        snapshot("live-widget-destination")

        // Also exercise delivery to a suspended process, without a relaunch.
        let draft = app.textViews["message-input"]
        draft.tap()
        draft.typeText("warm draft")
        if splitView {
            conversationRow("地图发布记录", in: app).tap()
            XCTAssertTrue(otherReply.waitForExistence(timeout: 5))
        } else { returnToConversationList(in: app) }
        XCTAssertTrue(summary.waitForNonExistence(timeout: 5))
        XCUIDevice.shared.press(.home)
        XCUIDevice.shared.system.open(URL(string: link)!)
        XCTAssertTrue(summary.waitForExistence(timeout: 6))
        XCTAssertEqual(draft.value as? String, "warm draft")
        XCTAssertFalse(otherReply.exists)
    }

    func testSharingToAnotherHostOnlyFillsSelectedMainConversation() {
        continueAfterFailure = false
        previewFixture(["history": "reset"])
        previewFixture(["history": "directory"])
        let app = XCUIApplication()
        app.launchArguments = ["--ui-live-history", "--ui-share-inbox", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let picker = app.navigationBars["选择会话"]
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["检查下载进度"].exists)
        app.buttons["稍后"].tap()
        XCTAssertTrue(picker.waitForNonExistence(timeout: 5))
        app.buttons["切换服务器"].tap()
        app.buttons["主机概览"].tap()
        let inbox = app.buttons["host-pending-shares"]
        XCTAssertTrue(inbox.waitForExistence(timeout: 5))
        snapshot("workspace-hosts")
        inbox.tap()
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        app.buttons["刷新主机"].tap()
        let prefix = "share-destination-10000000-0000-4000-8000-00000000000"
        let destinations = app.buttons.matching(identifier: prefix + "5")
        XCTAssertTrue(destinations.element(boundBy: 1).waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons[prefix + "1"].exists)
        snapshot("workspace-share")
        let search = app.searchFields["搜索主机、项目或对话"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("studio")
        XCTAssertTrue(destinations.element(boundBy: 1).waitForNonExistence(timeout: 5))
        XCTAssertEqual(destinations.count, 1)
        destinations.firstMatch.tap()
        XCTAssertTrue(picker.waitForNonExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["第 16 轮检查通过。"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["subagent-summary"].exists)
        XCTAssertEqual(app.textViews["message-input"].value as? String, "检查下载进度")
        snapshot("workspace-shared-draft")
        if UIDevice.current.userInterfaceIdiom != .pad { returnToConversationList(in: app) }
        let server = app.buttons["切换服务器"]
        XCTAssertTrue(server.waitForExistence(timeout: 5))
        XCTAssertTrue((server.value as? String)?.contains("Studio") == true)
        XCTAssertFalse(app.buttons["待分享 1"].exists)
    }

    func testSharedImagesRequirePreviewAndCanSkipOrRemoveMissingItems() {
        continueAfterFailure = false
        previewFixture(["history": "reset"])
        previewFixture(["history": "directory"])
        let app = XCUIApplication()
        app.launchArguments = ["--ui-live-history", "--ui-share-inbox", "--ui-share-stack",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let picker = app.navigationBars["选择会话"]
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        let preview = app.descendants(matching: .any)["share-image-preview"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["地铁线路图"].exists)
        snapshot("workspace-share-photo")
        let main = app.buttons.matching(identifier: "share-destination-10000000-0000-4000-8000-000000000000").firstMatch
        XCTAssertTrue(main.waitForExistence(timeout: 6))
        main.tap()
        let prompt = app.alerts["上传图片并加入草稿？"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        XCTAssertTrue(prompt.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Mac", "优化离线地图")).firstMatch.exists)
        prompt.buttons["取消"].tap()
        app.buttons["上一条分享"].tap()
        let badImage = app.descendants(matching: .any)["share-image-error"].firstMatch
        XCTAssertTrue(badImage.waitForExistence(timeout: 5))
        XCTAssertFalse(main.isEnabled)
        XCTAssertFalse(preview.exists)
        app.buttons["上一条分享"].tap()
        XCTAssertTrue(app.staticTexts["检查下载进度"].waitForExistence(timeout: 5))
        XCTAssertTrue(main.isEnabled)
        app.buttons["下一条分享"].tap()
        XCTAssertTrue(badImage.waitForExistence(timeout: 5))
        app.buttons["discard-share"].tap()
        app.alerts.firstMatch.buttons["取消"].tap()
        XCTAssertTrue(badImage.exists)
        app.buttons["discard-share"].tap()
        app.alerts.firstMatch.buttons["移除"].tap()
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["2 / 2"].exists)
        main.tap()
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        // The loopback preview server intentionally has no upload route.
        prompt.buttons["上传图片"].tap()
        let error = app.alerts["未能导入分享内容，请重新选择目标对话。"]
        XCTAssertTrue(error.waitForExistence(timeout: 8))
        error.buttons["好"].tap()
        XCTAssertTrue(preview.exists)
        app.buttons["稍后"].tap()
        XCTAssertTrue(picker.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["subagent-summary"].waitForExistence(timeout: 5))
        XCTAssertFalse((app.textViews["message-input"].value as? String)?.contains("地铁线路图") == true)
        if UIDevice.current.userInterfaceIdiom != .pad { returnToConversationList(in: app) }
        XCTAssertTrue(app.buttons["待分享 2"].waitForExistence(timeout: 5))
    }

    func testHostDiagnosticsSeparateSubscriptionFromControlAndRecover() {
        continueAfterFailure = false
        previewFixture(["history": "reset"])
        defer { previewFixture(["healthUnavailable": false]) }
        let app = XCUIApplication()
        app.launchArguments = ["--ui-live-history", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let settings = app.buttons["打开设置"]
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        settings.tap()
        let entry = app.descendants(matching: .any)["sync-diagnostics"].firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 6))
        entry.tap()
        func row(_ name: String) -> XCUIElement {
            app.descendants(matching: .any)["sync-" + name].firstMatch
        }
        func expect(_ name: String, _ value: String) {
            let condition = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: row(name))
            wait(for: [condition], timeout: 10)
        }
        expect("host", "可达")
        expect("global-stream", "已订阅")
        expect("codex", "未连接")
        expect("history", "主机本地记录")
        XCTAssertTrue(row("elapsed").exists)
        XCTAssertTrue(row("checked-at").exists)
        snapshot("workspace-diagnostics")
        let count = previewFixture(["healthUnavailable": true])["healthReads"] as? Int ?? 0
        expect("host", "检查失败")
        XCTAssertEqual(row("global-stream").value as? String, "已订阅")
        snapshot("workspace-diagnostics-unavailable")
        let second = previewFixture(["healthUnavailable": false])["healthReads"] as? Int ?? 0
        XCTAssertEqual(second, count + 1)
        expect("host", "可达")
        expect("global-stream", "已订阅")
        expect("codex", "未连接")
    }

    func testLiveGoalUsesPushWhileVisibleAndStopsReadingWhenDismissed() {
        continueAfterFailure = false
        previewFixture(["history": "reset", "goal": "reset"])
        defer { previewFixture(["goal": "clear"]) }
        let app = XCUIApplication()
        app.launchArguments = ["--ui-live-history", "--ui-dark-fixture",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let parent = conversationRow("优化离线地图", in: app)
        XCTAssertTrue(parent.waitForExistence(timeout: 10))
        parent.tap()
        XCTAssertTrue(app.buttons["subagent-summary"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "收藏的路线保存在本机")).firstMatch.waitForExistence(timeout: 6))
        XCTAssertEqual(previewFixture()["goalReads"] as? Int, 0)
        app.buttons["conversation-info"].tap()
        let goal = app.staticTexts["goal-objective"]
        let state = app.staticTexts["goal-status"]
        XCTAssertTrue(goal.waitForExistence(timeout: 5))
        XCTAssertEqual(state.label, "运行中")
        XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Token 预算")).firstMatch.exists)
        let copy = app.buttons["copy-resume-command"]
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        XCTAssertEqual(copy.value as? String, "codex resume 10000000-0000-4000-8000-000000000000")
        snapshot("live-goal")
        let initial = previewFixture()["goalReads"] as? Int
        XCTAssertEqual(initial, 1)
        previewFixture(["goal": "pause"])
        let paused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "已暂停"), object: state)
        wait(for: [paused], timeout: 3)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ AND value == %@", "Token 预算", "7,000 / 15,000")).firstMatch.exists)
        snapshot("live-goal-paused")
        previewFixture(["goal": "clear"])
        XCTAssertTrue(goal.waitForNonExistence(timeout: 3))
        XCTAssertEqual(previewFixture()["goalReads"] as? Int, initial)
        app.buttons["close-conversation-info"].tap()
        XCTAssertTrue(app.buttons["subagent-summary"].waitForExistence(timeout: 5))
        XCTAssertEqual(previewFixture(["goal": "clear"])["goalReads"] as? Int, initial)
    }

    // Start before the fixture's HTTP call. End only when the mobile control
    // can be reached through accessibility. This includes test runner overhead.
    private func verifyLiveUpdate(_ action: String, timeout: Duration, visible: () -> Bool,
                                  file: StaticString = #filePath, line: UInt = #line) {
        let start = ContinuousClock.now
        previewFixture(["history": action])
        repeat {
            if visible() {
                let elapsed = start.duration(to: .now)
                let parts = elapsed.components
                let ms = Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
                print("Cloudex live \(action) \(Int(ms.rounded())) ms")
                XCTAssertLessThan(elapsed, timeout, "Late mobile update for \(action)", file: file, line: line)
                return
            }
            Thread.sleep(forTimeInterval: 0.02)
        } while start.duration(to: .now) < timeout
        XCTFail("No visible mobile update for \(action)", file: file, line: line)
    }

    func testLiveHistoryUpdatesChildAndParentFromDisk() {
        continueAfterFailure = false
        previewFixture(["history": "reset"])
        let app = XCUIApplication()
        app.launchArguments = ["--ui-live-history", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let parent = conversationRow("优化离线地图", in: app)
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
        let result = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "只下载缺失的地图切片")).firstMatch
        verifyLiveUpdate("complete", timeout: .seconds(3)) { result.exists && result.isHittable }
        XCTAssertFalse(app.textViews["message-input"].isHittable)
        snapshot("live-child-complete")
        let process = app.buttons["process-toggle-map"]
        XCTAssertTrue(process.waitForExistence(timeout: 5))
        let restingToggle = process.frame
        XCTAssertGreaterThanOrEqual(restingToggle.height, 44)
        process.tap()
        XCTAssertTrue(progress.waitForExistence(timeout: 5))
        XCTAssertTrue(command.exists)
        XCTAssertFalse(app.buttons["滚动到最新消息"].exists)
        XCTAssertEqual(process.frame.minX, restingToggle.minX, accuracy: 1)
        XCTAssertEqual(process.frame.midY, restingToggle.midY, accuracy: 1)
        XCTAssertEqual(process.frame.width, restingToggle.width, accuracy: 1)
        snapshot("live-child-expanded")
        let verify = app.buttons["execution-toggle-verify"]
        verifyLiveUpdate("late-command", timeout: .seconds(4)) { verify.exists && verify.isHittable }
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
        verifyLiveUpdate("restart", timeout: .seconds(3)) { status.label == "运行中" && agent.isHittable }
        agent.tap()
        let latest = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "再测一次切换网络")).firstMatch
        XCTAssertTrue(latest.waitForExistence(timeout: 5))
    }

    func testLiveExpandedProcessReplacesCorrectedCommand() {
        continueAfterFailure = false
        previewFixture(["history": "reset"])
        previewFixture(["history": "complete"])
        let app = XCUIApplication()
        defer { app.terminate(); previewFixture(["history": "reset"]) }
        app.launchArguments = ["--ui-live-history", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let parent = conversationRow("优化离线地图", in: app)
        XCTAssertTrue(parent.waitForExistence(timeout: 10))
        parent.tap()
        let summary = app.buttons["subagent-summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        summary.tap()
        let child = app.buttons["subagent-row-10000000-0000-4000-8000-000000000001"]
        XCTAssertTrue(child.waitForExistence(timeout: 5))
        child.tap()
        let process = app.buttons["process-toggle-map"]
        XCTAssertTrue(process.waitForExistence(timeout: 6))
        process.tap()
        let original = app.staticTexts["npm test -- offline-map"]
        let corrected = app.staticTexts["npm test -- offline-gpx"]
        XCTAssertTrue(original.waitForExistence(timeout: 5))
        XCTAssertTrue(original.isHittable)
        XCTAssertFalse(corrected.exists)
        // No collapse, manual refresh or navigation between the two versions.
        verifyLiveUpdate("correct-command", timeout: .seconds(4)) { corrected.exists && corrected.isHittable }
        XCTAssertFalse(original.exists, "The corrected step still shows the previous command")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "正在模拟网络中断")).firstMatch.exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "只下载缺失的地图切片")).firstMatch.exists)
    }

    func testLiveSubagentFilterKeepsDetailThroughCompletionAndRestart() throws {
        continueAfterFailure = false
        previewFixture(["history": "reset"])
        let app = XCUIApplication()
        defer { app.terminate(); previewFixture(["history": "reset"]) }
        app.launchArguments = ["--ui-live-history", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let parent = conversationRow("优化离线地图", in: app)
        XCTAssertTrue(parent.waitForExistence(timeout: 10))
        parent.tap()
        let summary = app.buttons["subagent-summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        summary.tap()
        selectSubagentFilter("active", label: "运行中 · 1", in: app)
        let id = "10000000-0000-4000-8000-000000000001"
        let agent = app.buttons["subagent-row-" + id]
        let status = app.staticTexts["subagent-status-" + id]
        XCTAssertTrue(agent.waitForExistence(timeout: 5))
        XCTAssertEqual(status.label, "运行中")
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "subagent-row-")).count, 1)
        agent.tap()
        let progress = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "正在模拟网络中断")).firstMatch
        XCTAssertTrue(progress.waitForExistence(timeout: 6))
        let result = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "只下载缺失的地图切片")).firstMatch
        verifyLiveUpdate("complete", timeout: .seconds(3)) { result.exists && result.isHittable }
        XCTAssertFalse(app.textViews["message-input"].isHittable)

        // Navigate back inside the sheet, keeping the selected status filter.
        let bar = app.navigationBars.containing(.button, identifier: "subagents-close")
        let back = try XCTUnwrap(bar.buttons.allElementsBoundByIndex.filter(\.isHittable).min { $0.frame.minX < $1.frame.minX })
        XCTAssertNotEqual(back.identifier, "subagents-close")
        back.tap()
        let empty = app.staticTexts["没有匹配的子智能体"]
        XCTAssertTrue(empty.waitForExistence(timeout: 5))
        XCTAssertFalse(agent.exists)
        XCTAssertTrue(app.buttons["subagent-reset"].isHittable)
        snapshot("subagents-filter-active-empty")
        verifyLiveUpdate("restart", timeout: .seconds(3)) { agent.exists && agent.isHittable && status.label == "运行中" }
        XCTAssertFalse(empty.exists)
        XCTAssertTrue(app.buttons["subagent-reset"].isHittable)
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
            conversationRow("布局回归 CV", in: app).tap()
            let input = app.textViews["message-input"]
            XCTAssertTrue(input.waitForExistence(timeout: 10)); input.tap(); input.typeText("lost-response")
            app.buttons["queue-draft"].tap()
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "尚未确认入队")).firstMatch.waitForExistence(timeout: 10))
            let original = previewFixture()["items"] as? [[String: Any]]
            XCTAssertEqual(original?.count, 1)
            let originalID = original?.first?["id"] as? String
            XCTAssertNotNil(originalID)
            let menu = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "queue-actions-")).firstMatch
            menu.tap(); app.buttons["恢复到输入框核对"].tap()
            XCTAssertTrue(app.buttons["queue-draft"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["queue-draft"].isEnabled)
            XCTAssertEqual(input.value as? String, "lost-response")
            if cancel {
                menu.tap(); app.buttons["取消入队"].tap()
                XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "尚未确认取消")).firstMatch.waitForExistence(timeout: 10))
                XCTAssertFalse(app.buttons["queue-draft"].isEnabled)
                XCTAssertEqual(input.value as? String, "lost-response")
            }
            previewFixture(["dropQueueReplies": false])
            menu.tap(); app.buttons[cancel ? "取消入队" : "重试入队"].tap()
            let state = NSPredicate { _, _ in
                let items = self.previewFixture()["items"] as? [[String: Any]] ?? []
                return items.count == 1 && items[0]["id"] as? String == originalID
                    && items[0]["status"] as? String == (cancel ? "cancelled" : "pending")
            }
            // Server state is already durable; allow UI response to settle independently.
            XCTAssertTrue(state.evaluate(with: nil))
            if cancel {
                let removed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.staticTexts["lost-response"])
                wait(for: [removed], timeout: 5)
                XCTAssertEqual(input.value as? String, "lost-response")
                XCTAssertTrue(app.buttons["queue-draft"].isEnabled)
            } else {
                XCTAssertTrue(app.staticTexts["排队中"].waitForExistence(timeout: 5))
                XCTAssertNotEqual(input.value as? String, "lost-response")
            }
            snapshot(cancel ? "lost-cancel-response-recovered" : "lost-enqueue-response-recovered")
            app.terminate()
        }
    }
    func testQueueEditKeepsLocalTextWhenANewerEventOvertakesTheReply() {
        continueAfterFailure = false
        let newer = "更新地图前先检查网络"
        previewFixture(["reset": true, "account": "east", "seedEditor": true, "editBeforeReply": newer])
        let app = XCUIApplication()
        defer { app.terminate(); previewFixture(["reset": true, "account": "off"]) }
        app.launchArguments = ["--ui-live-history", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["CLOUDEX_TEST_PROFILE_ID"] = UUID().uuidString
        app.launch()
        let editor = app.textViews["queue-edit-input"]
        let edit = app.buttons["queue-actions-walk-later"]
        let original = conversationRow("查看东侧步道", in: app)
        func openEdit() {
            XCTAssertTrue(original.waitForExistence(timeout: 8))
            original.tap()
            XCTAssertTrue(edit.waitForExistence(timeout: 7))
            edit.tap()
            app.buttons["修改"].tap()
            XCTAssertTrue(editor.waitForExistence(timeout: 5))
        }
        openEdit()
        let local = "check first"
        replaceText(editor, with: local)
        app.buttons["queue-edit-save"].tap()
        XCTAssertTrue(app.staticTexts["queue-edit-latest"].waitForExistence(timeout: 6))
        XCTAssertEqual(editor.value as? String, local)
        XCTAssertEqual(app.staticTexts["queue-edit-latest"].label, newer)
        previewFixture(["account": "west"])
        XCTAssertTrue(conversationRow("查看西侧步道", in: app).waitForExistence(timeout: 8))
        previewFixture(["account": "east"])
        openEdit()
        XCTAssertEqual(editor.value as? String, newer)
        let restore = app.buttons["recover-interrupted-edit"]
        XCTAssertTrue(restore.waitForExistence(timeout: 4))
        restore.tap()
        XCTAssertEqual(editor.value as? String, local)
        XCTAssertEqual(app.staticTexts["queue-edit-latest"].label, newer)
        let replace = app.buttons["queue-edit-save"]
        XCTAssertEqual(replace.label, "替换")
        XCTAssertEqual(previewFixture()["queueEdits"] as? Int, 1)

        // A second update and cancellation may remove the item from the
        // visible queue before our own older successful POST returns.
        previewFixture(["editBeforeReply": "任务改期", "cancelBeforeReply": true])
        replace.tap()
        app.buttons["确认替换"].tap()
        let warning = app.staticTexts["queue-edit-error"]
        XCTAssertTrue(warning.waitForExistence(timeout: 6))
        XCTAssertEqual(warning.label, "这条消息已无法修改。")
        XCTAssertFalse(replace.exists)
        let copy = app.buttons["queue-edit-copy"]
        XCTAssertTrue(copy.isHittable && copy.isEnabled)
        XCTAssertEqual(copy.label, "复制消息")
        XCTAssertEqual(editor.value as? String, local)
        XCTAssertEqual(previewFixture()["queueEdits"] as? Int, 2)
        snapshot("queue-edit-retired")
    }

    func testQueueEditChecksOtherDevicesChangesBeforeReplacing() throws {
        continueAfterFailure = false
        previewFixture(["reset": true])
        let app = XCUIApplication()
        defer { app.terminate(); previewFixture(["reset": true]) }
        app.launchArguments = ["--ui-fixture", "--ui-queue-fixture", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        conversationRow("布局回归 CV", in: app).tap()
        let input = app.textViews["message-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        input.typeText("map")
        app.buttons["queue-draft"].tap()
        XCTAssertTrue(app.staticTexts["排队中"].waitForExistence(timeout: 5))
        func item() throws -> [String: Any] {
            let items = try XCTUnwrap(previewFixture()["items"] as? [[String: Any]])
            XCTAssertEqual(items.count, 1)
            return try XCTUnwrap(items.first)
        }
        func savedMessage() throws -> String {
            try XCTUnwrap((try item()["body"] as? [String: Any])?["message"] as? String)
        }
        let id = try XCTUnwrap(try item()["id"] as? String)
        app.buttons["queue-actions-" + id].tap()
        app.buttons["修改"].tap()
        let editor = app.textViews["queue-edit-input"]
        let save = app.buttons["queue-edit-save"]
        let confirm = app.buttons["确认替换"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        XCTAssertFalse(save.isEnabled)
        let mine = "Download maps over Wi-Fi only"
        replaceText(editor, with: mine)
        previewFixture(["busyEditor": true])
        save.tap()
        let warning = app.staticTexts["queue-edit-error"]
        XCTAssertTrue(warning.waitForExistence(timeout: 5))
        XCTAssertEqual(warning.label, "另一台设备正在操作，请稍后重试。")
        XCTAssertTrue(save.isEnabled)
        XCTAssertEqual(editor.value as? String, mine)
        XCTAssertEqual(try savedMessage(), "map")
        let theirs = "下载离线地图前，先备份已收藏的路线。"
        previewFixture(["concurrentEdit": theirs])
        save.tap()
        let comparison = app.staticTexts["queue-edit-latest"]
        XCTAssertTrue(comparison.waitForExistence(timeout: 6))
        XCTAssertEqual(comparison.label, theirs)
        XCTAssertEqual(editor.value as? String, mine)
        XCTAssertEqual(try savedMessage(), theirs)
        XCTAssertEqual(save.label, "替换")
        snapshot("queue-edit-comparison")
        // The selectable text exposes its whole form row as a single target.
        XCTAssertEqual(comparison.frame.midX, editor.frame.midX, accuracy: 1)
        XCTAssertEqual(comparison.frame.minX, app.frame.minX + 16, accuracy: 1)
        XCTAssertEqual(editor.frame.minX, comparison.frame.minX + 16, accuracy: 1)
        XCTAssertFalse(app.buttons["queue-edit-read-more"].exists)
        XCTAssertLessThan(comparison.frame.maxY, editor.frame.minY)
        save.tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 3))
        XCTAssertEqual(previewFixture()["queueEdits"] as? Int, 2)
        // The version being reviewed can itself change before the user confirms.
        let newer = """
        只在接入无线网络后更新离线地图。如果网络中断，请保留已下载的部分，等连接恢复后继续。

        1. 先备份已收藏的路线，记录每条路线的名称和最后修改时间。
        2. 检查手机剩余空间。空间不足时，列出可以清理的地图包，等我确认。
        3. 下载完成后核对地图版本，检查路线是否仍可离线使用。

        完成后列出更新的区域和本次下载量。若有失败的区域，说明原因，不要删除旧版本。
        """
        previewFixture(["concurrentEdit": newer])
        confirm.tap()
        let readMore = app.buttons["queue-edit-read-more"]
        XCTAssertTrue(readMore.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(readMore.frame.height, 44)
        XCTAssertTrue(readMore.isHittable)
        XCTAssertLessThan(readMore.frame.maxY, editor.frame.minY)
        XCTAssertTrue(editor.isHittable && save.isHittable)
        XCTAssertEqual(editor.value as? String, mine)
        XCTAssertEqual(try savedMessage(), newer)
        snapshot("queue-edit-comparison-long")
        readMore.tap()
        let whole = app.staticTexts["queue-edit-full-text"]
        XCTAssertTrue(whole.waitForExistence(timeout: 5))
        XCTAssertEqual(whole.label, newer)
        snapshot("queue-edit-comparison-detail")
        app.navigationBars["队列中的消息"].buttons.firstMatch.tap()
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        XCTAssertEqual(editor.value as? String, mine)
        XCTAssertEqual(previewFixture()["queueEdits"] as? Int, 3)
        save.tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 3))
        confirm.tap()
        XCTAssertTrue(editor.waitForNonExistence(timeout: 6))
        XCTAssertEqual(try savedMessage(), mine)
        XCTAssertEqual(try item()["id"] as? String, id)
        XCTAssertEqual(previewFixture()["queueEdits"] as? Int, 4)
    }

    func testQueueEditLostReplyKeepsChangesUntilManualRetry() throws {
        continueAfterFailure = false
        previewFixture(["reset": true])
        defer { previewFixture(["dropQueueReplies": false]) }
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-queue-fixture", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        conversationRow("布局回归 CV", in: app).tap()
        let input = app.textViews["message-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        input.typeText("original")
        app.buttons["queue-draft"].tap()
        XCTAssertTrue(app.staticTexts["排队中"].waitForExistence(timeout: 5))
        let items = previewFixture(["dropQueueReplies": true])["items"] as? [[String: Any]]
        let id = try XCTUnwrap(items?.first?["id"] as? String)
        let menu = app.buttons["queue-actions-" + id]
        menu.tap()
        app.buttons["修改"].tap()
        let editor = app.textViews["queue-edit-input"]
        let save = app.buttons["queue-edit-save"]
        let cancel = app.buttons["queue-edit-cancel"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        XCTAssertEqual(editor.value as? String, "original")
        replaceText(editor, with: "")
        XCTAssertFalse(save.isEnabled)
        editor.typeText("revised")
        save.tap()
        XCTAssertTrue(app.staticTexts["queue-edit-error"].waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, "revised")
        XCTAssertTrue(save.isEnabled && cancel.isEnabled)
        snapshot("queue-edit-unconfirmed")
        let bar = app.navigationBars["修改排队消息"]
        bar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
            .press(forDuration: 0.08, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)))
        XCTAssertTrue(editor.isHittable)
        XCTAssertEqual(editor.value as? String, "revised")

        // The controller committed the first edit before dropping its reply.
        let committed = previewFixture(["dropQueueReplies": false])["items"] as? [[String: Any]]
        XCTAssertEqual((committed?.first?["body"] as? [String: Any])?["message"] as? String, "revised")
        // Refocusing can place the caret at either end. Insert text, then
        // require the exact value the user saw to be persisted to the same ID.
        editor.tap()
        editor.typeText("!")
        let confirmed = try XCTUnwrap(editor.value as? String)
        XCTAssertEqual(confirmed.count, "revised!".count)
        XCTAssertEqual(confirmed.replacingOccurrences(of: "!", with: ""), "revised")
        save.tap()
        XCTAssertTrue(editor.waitForNonExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts[confirmed].waitForExistence(timeout: 5))
        menu.tap()
        app.buttons["修改"].tap()
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        XCTAssertEqual(editor.value as? String, confirmed)
        editor.tap()
        editor.typeText(" discard")
        XCTAssertTrue((editor.value as? String)?.contains("discard") == true)
        cancel.tap()
        XCTAssertTrue(editor.waitForNonExistence(timeout: 5))
        let final = try XCTUnwrap(previewFixture()["items"] as? [[String: Any]])
        XCTAssertEqual(final.count, 1)
        XCTAssertEqual(final.first?["id"] as? String, id)
        XCTAssertEqual((final.first?["body"] as? [String: Any])?["message"] as? String, confirmed)
    }

    func testQuickFillWhileChoosingChineseCharactersKeepsBothInputs() throws {
        let app = sentMessageEditingApp(extraArguments: ["--ui-marked-text"])
        let input = app.textViews["message-input"]
        input.tap()
        let marked = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "ni"), object: input)
        wait(for: [marked], timeout: 5)
        XCTAssertFalse(app.buttons["发送消息"].isEnabled)
        let fill = try XCTUnwrap(app.buttons.matching(identifier: "填充到输入框").allElementsBoundByIndex.last(where: { $0.isHittable }))
        fill.tap()
        let expected = "ni\n\n检查第 6 轮消息"
        XCTAssertEqual(input.value as? String, expected)
        XCTAssertTrue(app.buttons["发送消息"].isEnabled)
        input.typeText("!")
        let value = try XCTUnwrap(input.value as? String)
        XCTAssertEqual(value.count, expected.count + 1)
        XCTAssertEqual(value.replacingOccurrences(of: "!", with: ""), expected)
    }

    func testTypingDuringTheFirstSendCannotQueueAheadOfIt() throws {
        continueAfterFailure = false
        previewFixture(["reset": true, "fastMessage": true, "holdFirstMessage": true])
        let app = XCUIApplication()
        defer { app.terminate(); previewFixture(["reset": true]) }
        app.launchArguments = ["--ui-fixture", "--ui-preview-fixture", "-AppleLanguages", "(zh-Hans)"]
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        conversationRow("布局回归 CV", in: app).tap()
        let input = app.textViews["message-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        input.typeText("first")
        app.buttons["发送消息"].tap()
        input.typeText("second")
        let enqueue = app.buttons["queue-draft"]
        XCTAssertTrue(enqueue.waitForExistence(timeout: 4))
        XCTAssertFalse(enqueue.isEnabled)
        XCTAssertEqual(input.value as? String, "second")
        let pending = previewFixture()
        XCTAssertEqual(pending["messageWrites"] as? Int, 1)
        XCTAssertEqual((pending["items"] as? [[String: Any]])?.count, 0)
        previewFixture(["fastMessage": true])
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: enqueue)
        wait(for: [ready], timeout: 5)
        XCTAssertEqual(input.value as? String, "second")
        enqueue.tap()
        XCTAssertTrue(app.staticTexts["排队中"].waitForExistence(timeout: 5))
        let items = try XCTUnwrap(previewFixture()["items"] as? [[String: Any]])
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual((items.first?["body"] as? [String: Any])?["message"] as? String, "second")
    }

    func testFastSendDoubleTapDoesNotInterruptNewTurn() {
        verifyRapidSend(immediateReply: false)
    }

    func testImmediateSendTripleTapDoesNotInterruptNewTurn() {
        verifyRapidSend(immediateReply: true)
    }

    private func verifyRapidSend(immediateReply: Bool) {
        continueAfterFailure = false
        previewFixture(["reset": true, "fastMessage": true, "slowStop": immediateReply])
        let app = XCUIApplication()
        defer { app.terminate(); previewFixture(["reset": true]) }
        app.launchArguments = ["--ui-fixture", "--ui-preview-fixture", "-AppleLanguages", "(zh-Hans)"]
        if immediateReply { app.launchArguments.append("--ui-fast-ack") }
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        conversationRow("布局回归 CV", in: app).tap()
        let input = app.textViews["message-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        input.typeText("start now")
        let send = app.buttons["发送消息"]
        XCTAssertTrue(send.isHittable && send.isEnabled)
        let target = send.frame
        if immediateReply {
            send.tap(withNumberOfTaps: 3, numberOfTouches: 1)
        } else {
            send.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).doubleTap()
        }
        XCTAssertEqual(previewFixture()["stopWrites"] as? Int, 0)
        let stop = app.buttons["停止任务"]
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        XCTAssertEqual(stop.frame.midX, target.midX, accuracy: 1)
        XCTAssertEqual(stop.frame.midY, target.midY, accuracy: 1)
        let sent = previewFixture()
        XCTAssertEqual(sent["messageWrites"] as? Int, immediateReply ? 0 : 1)
        XCTAssertEqual(sent["stopWrites"] as? Int, 0)
        XCTAssertTrue(stop.isEnabled && stop.isHittable)
        if immediateReply { stop.doubleTap() }
        else { stop.tap() }
        let stopped = previewFixture()
        XCTAssertEqual(stopped["stopWrites"] as? Int, 1)
        XCTAssertEqual(stopped["stopTarget"] as? String, "fast-turn")
    }

    func testSentEditCanBeRecoveredOnlyAtOriginalMessage() {
        verifyInterruptedEdit(queued: false)
    }

    func testQueueEditCanBeRecoveredOnlyAtOriginalMessage() {
        verifyInterruptedEdit(queued: true)
    }

    private func verifyInterruptedEdit(queued: Bool) {
        continueAfterFailure = false
        previewFixture(["reset": true, "account": "east", "seedEditor": queued])
        let app = XCUIApplication()
        defer { app.terminate(); previewFixture(["reset": true, "account": "off"]) }
        app.launchArguments = ["--ui-live-history", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["CLOUDEX_TEST_PROFILE_ID"] = UUID().uuidString
        app.launch()
        let prefix = queued ? "queue-edit-" : "sent-message-edit-"
        let editor = app.textViews[prefix + "input"]
        let cancel = app.buttons[prefix + "cancel"]
        let restore = app.buttons["recover-interrupted-edit"]
        let original = queued ? "walk later" : "步道可以通行吗？"
        let changed = "private revision"
        func open(_ name: String) {
            let row = conversationRow(name, in: app)
            XCTAssertTrue(row.waitForExistence(timeout: 10))
            row.tap()
            openEditor()
        }
        func openEditor() {
            let action = app.buttons[queued ? "queue-actions-walk-later" : "edit-message-ask"]
            XCTAssertTrue(action.waitForExistence(timeout: 7))
            action.tap()
            if queued { app.buttons["修改"].tap() }
            XCTAssertTrue(editor.waitForExistence(timeout: 5))
            XCTAssertEqual(editor.value as? String, original)
        }
        open("查看东侧步道")
        XCTAssertFalse(restore.exists)
        replaceText(editor, with: changed)
        XCTAssertEqual(editor.value as? String, changed)
        // A different account returns identical message IDs and original text.
        previewFixture(["account": "west", "seedEditor": queued])
        XCTAssertTrue(editor.waitForNonExistence(timeout: 7))
        open("查看西侧步道")
        XCTAssertFalse(restore.exists)
        cancel.tap()
        previewFixture(["account": "east"])
        open("查看东侧步道")
        XCTAssertTrue(restore.waitForExistence(timeout: 3))
        snapshot(queued ? "queue-edit-recovery" : "sent-edit-recovery")
        restore.tap()
        XCTAssertEqual(editor.value as? String, changed)
        XCTAssertFalse(restore.exists)
        cancel.tap()
        XCTAssertTrue(editor.waitForNonExistence(timeout: 5))
        openEditor()
        XCTAssertFalse(restore.exists)
        XCTAssertEqual(previewFixture()["queueEdits"] as? Int, 0)
    }

    func testSlowFirstEnqueueKeepsTapOrder() {
        continueAfterFailure = false
        previewFixture(["reset": true, "delayFirstEnqueue": true])
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-queue-fixture", "-AppleLanguages", "(zh-Hans)"]
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        conversationRow("布局回归 CV", in: app).tap()
        let input = app.textViews["message-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        input.typeText("first")
        app.buttons["发送方式"].tap()
        let steer = app.buttons["立即补充当前任务"]
        XCTAssertTrue(steer.waitForExistence(timeout: 4))
        snapshot("queue-send-options")
        let queued = app.buttons["queue-send-next"]
        XCTAssertTrue(queued.isHittable)
        queued.tap()
        XCTAssertEqual(input.value as? String ?? "", "")
        input.tap()
        input.typeText("second")
        let queue = app.buttons["queue-draft"]
        XCTAssertEqual(queue.label, "排队")
        queue.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.5)).doubleTap()
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.staticTexts.matching(identifier: "排队中").count == 2 }, object: nil)
        wait(for: [settled], timeout: 10)
        XCTAssertEqual((previewFixture()["items"] as? [[String: Any]])?.compactMap { ($0["body"] as? [String: Any])?["message"] as? String }, ["first", "second"])
        XCTAssertEqual(previewFixture()["stopWrites"] as? Int, 0)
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
        conversationRow("布局回归 CV", in: app).tap()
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
        conversationRow("布局回归 CV", in: app).tap()
        let input = app.textViews["message-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        let token = String(UUID().uuidString.prefix(6))
        for index in 1...3 {
            input.tap(); input.typeText("queue-\(token)-\(index)")
            app.buttons["queue-draft"].tap()
            XCTAssertTrue(app.staticTexts["queue-\(token)-\(index)"].waitForExistence(timeout: 5))
        }
        snapshot("three-independent-queued-messages")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "无法同步队列")).firstMatch.exists)
        app.terminate(); app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        conversationRow("布局回归 CV", in: app).tap()
        XCTAssertTrue(app.staticTexts["queue-\(token)-3"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "queue-\(token)-1", "queue-\(token)-2")).firstMatch.exists)
        snapshot("queue-restored-after-relaunch")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "无法同步队列")).firstMatch.exists)
    }
    func testDirectoryWhileTypingPreservesDraftAndSearch() {
        continueAfterFailure = false
        previewFixture(["reset": true])
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-preview-fixture", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        conversationRow("布局回归 CV", in: app).tap()
        let input = app.textViews["message-input"]
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        input.typeText("draft")
        XCTAssertTrue(keyboard.isHittable)
        app.buttons["打开侧边面板"].tap()

        let search = app.descendants(matching: .any).matching(identifier: "directory-search").firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("html")
        XCTAssertTrue(keyboard.isHittable)
        let tabs = app.segmentedControls.buttons
        tabs["文件"].tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Docs")).firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        tabs["对话"].tap()
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        XCTAssertEqual(search.value as? String, "html")
        XCTAssertFalse(keyboard.exists)
        snapshot("directory-preserved-query")

        let bar = app.navigationBars["对话目录"]
        XCTAssertTrue(bar.waitForExistence(timeout: 5))
        let handle = bar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        handle.press(forDuration: 0.08, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)))
        XCTAssertTrue(bar.waitForNonExistence(timeout: 5))
        XCTAssertTrue(input.isHittable)
        XCTAssertEqual(input.value as? String, "draft")
        input.tap()
        input.typeText("7")
        let edited = input.value as? String
        XCTAssertEqual(edited?.count, 6)
        XCTAssertEqual(edited?.replacingOccurrences(of: "7", with: ""), "draft")
    }

    func testReviewPagesHiddenLinesAndDetectsSameLengthChanges() {
        continueAfterFailure = false
        previewFixture(["reset": true, "longReview": true, "changeHiddenLineOnce": true])
        defer { previewFixture(["reset": true]) }
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-preview-fixture", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        conversationRow("布局回归 CV", in: app).tap()
        XCTAssertTrue(app.textViews["message-input"].waitForExistence(timeout: 10))
        app.buttons["打开侧边面板"].tap()
        app.segmentedControls.buttons["审阅"].tap()
        let first = app.buttons["展开 48 行（共隐藏 50 行）"]
        let tail = app.buttons["展开隐藏的 2 行"]
        let last = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "verifyChecksum")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 8))
        first.tap()
        let change = app.alerts.staticTexts["文件已变化，请刷新审阅后重试。"]
        XCTAssertTrue(change.waitForExistence(timeout: 5))
        snapshot("workspace-review-changed")
        app.alerts.buttons["刷新"].tap()
        XCTAssertTrue(change.waitForNonExistence(timeout: 5))
        XCTAssertTrue(first.isHittable && first.isEnabled)
        first.tap()
        XCTAssertTrue(tail.waitForExistence(timeout: 5))
        XCTAssertFalse(last.exists)
        for _ in 0..<6 where !tail.isHittable { app.swipeUp() }
        XCTAssertTrue(tail.isHittable)
        snapshot("workspace-review-partial")
        tail.tap()
        XCTAssertTrue(last.waitForExistence(timeout: 5))
        XCTAssertFalse(first.exists || tail.exists)
    }

    func testWorkspaceFilesReviewAndAttachments() {
        continueAfterFailure = false
        previewFixture(["reset": true, "failDirectoryOnce": true])
        defer { previewFixture(["failDirectoryOnce": false]) }
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-preview-fixture", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        conversationRow("布局回归 CV", in: app).tap()
        XCTAssertTrue(app.textViews["message-input"].waitForExistence(timeout: 10))
        app.buttons["打开侧边面板"].tap()
        let tabs = app.segmentedControls.buttons
        XCTAssertTrue(tabs["文件"].waitForExistence(timeout: 5))
        tabs["文件"].tap()

        func file(_ name: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        }
        let docs = file("Docs")
        let release = file("Release.md")
        XCTAssertTrue(docs.waitForExistence(timeout: 8))
        XCTAssertTrue(file("CachePolicy.swift").isHittable)
        snapshot("workspace-files")
        file("Drafts").tap()
        XCTAssertTrue(app.staticTexts["0 个文件"].waitForExistence(timeout: 5))
        snapshot("workspace-files-empty")
        let back = app.buttons["workspace-folder-back"]
        XCTAssertTrue(back.isHittable && back.isEnabled)
        back.tap()
        XCTAssertTrue(docs.waitForExistence(timeout: 5))
        docs.tap()
        let retry = app.buttons["重新读取"]
        XCTAssertTrue(retry.waitForExistence(timeout: 5))
        XCTAssertFalse(release.exists)
        snapshot("workspace-files-retry")
        retry.tap()
        XCTAssertTrue(release.waitForExistence(timeout: 5))
        release.tap()
        XCTAssertTrue(app.staticTexts["断网重连后只补齐缺失的地图切片。"].waitForExistence(timeout: 8))
        snapshot("workspace-file-preview")
        app.buttons["完成"].firstMatch.tap()
        let root = app.buttons["返回文件夹，CV"]
        XCTAssertTrue(root.waitForExistence(timeout: 5))
        root.tap()
        XCTAssertTrue(docs.waitForExistence(timeout: 5))

        tabs["审阅"].tap()
        let collapse = app.buttons["收起文件差异"]
        let expand = app.buttons["展开文件差异"]
        let hidden = app.buttons["展开隐藏的 2 行"]
        let context = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "verifyChecksum")).firstMatch
        XCTAssertTrue(hidden.waitForExistence(timeout: 8))
        XCTAssertFalse(context.exists)
        snapshot("workspace-review")
        collapse.tap()
        XCTAssertTrue(expand.waitForExistence(timeout: 5))
        XCTAssertTrue(hidden.waitForNonExistence(timeout: 5))
        expand.tap()
        XCTAssertTrue(hidden.waitForExistence(timeout: 5))
        hidden.tap()
        XCTAssertTrue(context.waitForExistence(timeout: 5))
        XCTAssertFalse(hidden.exists)
        snapshot("workspace-review-expanded")
        app.buttons["关闭侧边面板"].tap()

        app.buttons["添加附件"].tap()
        app.buttons["电脑文件"].tap()
        XCTAssertTrue(docs.waitForExistence(timeout: 5))
        docs.tap()
        XCTAssertTrue(release.waitForExistence(timeout: 5))
        snapshot("workspace-file-picker")
        release.tap()
        let remove = app.buttons["移除Release.md"]
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        snapshot("workspace-file-attached")
        remove.tap()
        XCTAssertTrue(remove.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.textViews["message-input"].isHittable)

        // A new conversation without a working directory may still select a source explicitly.
        returnToConversationList(in: app)
        app.buttons["new-conversation-menu"].tap()
        app.buttons["无项目"].tap()
        let composer = app.textViews["message-input"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.tap()
        composer.typeText("files")
        app.buttons["添加附件"].tap()
        app.buttons["电脑文件"].tap()
        let source = file("/ui/CV")
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        XCTAssertFalse(docs.exists)
        source.tap()
        XCTAssertTrue(docs.waitForExistence(timeout: 5))
        docs.tap()
        XCTAssertTrue(release.waitForExistence(timeout: 5))
        release.tap()
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "files")
        XCTAssertFalse(app.navigationBars.staticTexts["CV"].exists)
        remove.tap()
    }

    func testFilePreviewAndPlanMode() {
        continueAfterFailure = false
        previewFixture(["reset": true])
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-preview-fixture", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.buttons["展开CV"].waitForExistence(timeout: 10))
        app.buttons["展开CV"].tap()
        conversationRow("布局回归 CV", in: app).tap()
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
        conversationRow("断线后恢复对话", in: app).tap()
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
        conversationRow("优化长对话的滚动手感", in: app).tap()
        XCTAssertTrue(app.textViews["message-input"].waitForExistence(timeout: 5))
        snapshot("workspace-chat-dark")
    }

    func testConversationInfoShowsGoalBudgetAndUsageOnlyForTheSelectedConversation() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-workspace-fixture", "--ui-goal-fixture",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let first = conversationRow("断线后恢复对话", in: app)
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        first.tap()
        let info = app.buttons["conversation-info"]
        XCTAssertTrue(info.waitForExistence(timeout: 6))
        snapshot("workspace-conversation-title")
        info.tap()
        let goal = app.staticTexts["goal-objective"]
        XCTAssertTrue(goal.waitForExistence(timeout: 5))
        XCTAssertTrue(goal.label.contains("保留未发草稿"))
        XCTAssertEqual(app.staticTexts["goal-status"].label, "运行中")
        func valueRow(_ title: String, _ value: String) -> XCUIElement {
            app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ AND value == %@", title, value)).firstMatch
        }
        snapshot("workspace-conversation-info")
        XCTAssertTrue(valueRow("运行时间", "7分18秒").exists)
        XCTAssertTrue(valueRow("Token 预算", "24,860 / 60,000").exists)
        XCTAssertTrue(valueRow("本轮剩余", "109,512").exists)
        if UIDevice.current.userInterfaceIdiom == .pad {
            app.scrollViews.containing(.staticText, identifier: "goal-objective").firstMatch.swipeUp()
        } else { app.swipeUp() }
        XCTAssertTrue(valueRow("合计", "52,050").isHittable)
        snapshot("workspace-token-usage")
        let done = app.buttons["close-conversation-info"]
        done.tap()
        XCTAssertTrue(info.waitForExistence(timeout: 5))
        returnToConversationList(in: app)
        let second = conversationRow("更新离线地图资源", in: app)
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        second.tap()
        XCTAssertTrue(app.textViews["message-input"].waitForExistence(timeout: 6))
        info.tap()
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        XCTAssertFalse(goal.exists)
        XCTAssertFalse(app.staticTexts["上下文窗口"].exists)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "工作目录，/ui/City Atlas")).firstMatch.exists)
        let copy = app.buttons["copy-conversation-id"]
        XCTAssertTrue(copy.isHittable)
        XCTAssertEqual(copy.value as? String, "workspace-1-0")
        XCTAssertFalse(app.buttons["copy-resume-command"].exists)
        snapshot("workspace-conversation-no-goal")
        done.tap()
    }

    func testWorkspaceFiltersAccessibleEnglish() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-workspace-fixture", "--ui-status-filter", "--ui-read-states",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityM"]
        app.launch()
        let toggle = app.buttons["recent-toggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        toggle.tap()
        let drafts = app.buttons["recent-filter-drafts"]
        XCTAssertTrue(drafts.waitForExistence(timeout: 5))
        let unread = app.buttons["recent-filter-unread"]
        XCTAssertTrue(unread.waitForExistence(timeout: 5))
        XCTAssertEqual(unread.value as? String, "2")
        snapshot("workspace-filters-accessible-en")
        for key in ["all", "unread", "pending", "running", "drafts"] {
            let button = app.buttons["recent-filter-" + key]
            XCTAssertGreaterThanOrEqual(button.frame.height, 43.5)
            XCTAssertGreaterThanOrEqual(button.frame.minX, app.frame.minX)
            XCTAssertLessThanOrEqual(button.frame.maxX, app.frame.maxX)
        }
        if !drafts.isHittable { app.buttons["recent-filter-all"].swipeUp() }
        XCTAssertTrue(drafts.isHittable)
        drafts.tap()
        XCTAssertTrue(app.buttons["Show All Conversations"].waitForExistence(timeout: 5))
        snapshot("workspace-filters-empty-en")
    }


    func testWorkspaceConversationFilters() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-workspace-fixture", "--ui-status-filter",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        func row(_ title: String) -> XCUIElement {
            conversationRow(title, in: app)
        }
        let toggle = app.buttons["recent-toggle"]
        let all = app.buttons["recent-filter-all"]
        let pending = app.buttons["recent-filter-pending"]
        let running = app.buttons["recent-filter-running"]
        let drafts = app.buttons["recent-filter-drafts"]
        let notes = row("合并重复的读书笔记")
        let pinned = row("整理十一月书单")
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        XCTAssertFalse(pending.exists)
        toggle.tap()
        XCTAssertTrue(drafts.waitForExistence(timeout: 5))
        XCTAssertEqual(all.value as? String, "11")
        XCTAssertEqual(pending.value as? String, "2")
        XCTAssertEqual(running.value as? String, "2")
        XCTAssertEqual(drafts.value as? String, "0")
        XCTAssertFalse(app.buttons["展开Cloudex"].exists)
        snapshot("workspace-all")
        running.tap()
        XCTAssertTrue(pinned.waitForExistence(timeout: 5))
        XCTAssertTrue(row("断线后恢复对话").exists)
        XCTAssertFalse(notes.exists)
        XCTAssertFalse(row("资料助手").exists)
        XCTAssertFalse(row("更新离线地图资源").exists)
        snapshot("workspace-running")
        drafts.tap()
        XCTAssertTrue(app.staticTexts["没有草稿"].waitForExistence(timeout: 5))
        app.buttons["显示全部对话"].tap()
        XCTAssertTrue(notes.waitForExistence(timeout: 5))
        pending.tap()
        XCTAssertTrue(row("更新离线地图资源").exists)
        XCTAssertTrue(notes.isHittable)
        XCTAssertFalse(row("书单助手").exists)
        XCTAssertFalse(pinned.exists)
        snapshot("workspace-pending")
        notes.tap()
        let composer = app.textViews["message-input"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.tap()
        composer.typeText("Notes draft")
        returnToConversationList(in: app)
        XCTAssertTrue(drafts.waitForExistence(timeout: 5))
        XCTAssertEqual(drafts.value as? String, "1")
        drafts.tap()
        XCTAssertTrue(notes.waitForExistence(timeout: 5))
        XCTAssertFalse(row("更新离线地图资源").exists)
        snapshot("workspace-drafts")
        let search = app.textFields["搜索对话"]
        search.tap()
        XCTAssertTrue(drafts.waitForNonExistence(timeout: 5))
        search.typeText("GPX")
        XCTAssertTrue(row("把步行路线导出为 GPX").waitForExistence(timeout: 5))
        app.buttons["退出搜索"].tap()
        XCTAssertFalse(drafts.exists)
        toggle.tap()
        XCTAssertTrue(pinned.waitForExistence(timeout: 5))
        XCTAssertTrue(notes.exists)
        toggle.tap()
        XCTAssertTrue(app.buttons["展开Cloudex"].waitForExistence(timeout: 5))
        XCTAssertFalse(pending.exists)
    }


    func testManageCodexConversations() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-workspace-fixture", "--ui-thread-actions",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let original = conversationRow("合并重复的读书笔记", in: app)
        XCTAssertTrue(original.waitForExistence(timeout: 10))
        original.press(forDuration: 0.9)
        let rename = app.buttons["重命名"].firstMatch
        XCTAssertTrue(rename.waitForExistence(timeout: 5))
        rename.tap()
        let field = app.textFields["thread-name"]
        let confirm = app.buttons["confirm-thread-action"]
        XCTAssertTrue(field.waitForExistence(timeout: 6))
        XCTAssertEqual(field.value as? String, "合并重复的读书笔记")
        XCTAssertFalse(confirm.isEnabled)
        app.buttons["清除名称"].tap()
        XCTAssertFalse(confirm.isEnabled)
        field.tap()
        field.typeText("Atlas notes")
        XCTAssertTrue(confirm.isHittable && confirm.isEnabled)
        snapshot("workspace-rename")
        confirm.tap()
        let renamed = conversationRow("Atlas notes", in: app)
        XCTAssertTrue(renamed.waitForExistence(timeout: 6))
        renamed.swipeLeft()
        XCTAssertTrue(app.buttons["归档"].firstMatch.waitForExistence(timeout: 4))
        app.buttons["归档"].firstMatch.tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["仅在这台主机的 Cloudex 中归档。排队消息将暂停。"].exists)
        confirm.tap()
        XCTAssertTrue(renamed.waitForNonExistence(timeout: 6))
        app.buttons["切换服务器"].firstMatch.tap()
        let archive = app.buttons["archived-conversations"].firstMatch
        XCTAssertTrue(archive.waitForExistence(timeout: 4))
        archive.tap()
        XCTAssertTrue(renamed.waitForExistence(timeout: 6))
        snapshot("workspace-archived")
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        search.tap()
        search.typeText("Atlas")
        XCTAssertTrue(renamed.isHittable)
        renamed.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 4))
        snapshot("workspace-restore")
        alert.buttons["恢复"].tap()
        XCTAssertTrue(app.staticTexts["没有已归档的对话"].waitForExistence(timeout: 5))
        app.buttons["完成"].firstMatch.tap()
        XCTAssertTrue(renamed.waitForExistence(timeout: 6))
        XCTAssertFalse(original.exists)
    }

    func testDirectoryBookmarksStayInTheirConversation() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-workspace-fixture", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        func open(_ name: String) {
            let item = conversationRow(name, in: app)
            XCTAssertTrue(item.waitForExistence(timeout: 8))
            item.tap()
            XCTAssertTrue(app.textViews["message-input"].waitForExistence(timeout: 5))
            app.buttons["打开侧边面板"].tap()
        }
        func back() {
            app.buttons["关闭侧边面板"].tap()
            returnToConversationList(in: app)
        }

        open("断线后恢复对话")
        let pin = app.buttons["directory-bookmark-workspace-turn"]
        let filter = app.buttons["directory-bookmarks"]
        XCTAssertTrue(pin.waitForExistence(timeout: 5))
        XCTAssertEqual(pin.label, "添加本机书签")
        pin.tap()
        XCTAssertEqual(pin.label, "移除本机书签")
        filter.tap()
        XCTAssertTrue(app.buttons["directory-user-workspace-user"].isHittable)
        snapshot("workspace-directory-bookmark")
        back()
        // Both fixtures deliberately use the same turn and message IDs.
        open("更新离线地图资源")
        XCTAssertTrue(filter.waitForExistence(timeout: 5))
        filter.tap()
        XCTAssertTrue(app.staticTexts["暂无书签"].waitForExistence(timeout: 5))
        back()
        open("断线后恢复对话")
        XCTAssertTrue(pin.waitForExistence(timeout: 5))
        XCTAssertEqual(pin.label, "移除本机书签")
        filter.tap()
        pin.tap()
        XCTAssertTrue(app.staticTexts["暂无书签"].waitForExistence(timeout: 5))
        app.buttons["显示全部消息"].firstMatch.tap()
        XCTAssertTrue(pin.waitForExistence(timeout: 5))
        app.buttons["directory-user-workspace-user"].tap()
        XCTAssertTrue(filter.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.textViews["message-input"].isHittable)
    }

    func testBranchDropsRemovedSourceReplyOutsideTheLatestPage() {
        continueAfterFailure = false
        previewFixture(["history": "branch"])
        defer { previewFixture(["history": "reset"]) }
        let app = XCUIApplication()
        app.launchArguments = ["--ui-live-history", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let branch = conversationRow("地图修改版", in: app)
        XCTAssertTrue(branch.waitForExistence(timeout: 10))
        branch.tap()
        let latest = app.staticTexts["路线 14 可用。"]
        XCTAssertTrue(latest.waitForExistence(timeout: 6))
        app.buttons["打开侧边面板"].tap()
        let reply = app.buttons["directory-assistant-map-answer"]
        XCTAssertTrue(reply.waitForExistence(timeout: 6))
        reply.tap()
        let removed = app.staticTexts["旧版路线需要检查。"]
        XCTAssertTrue(removed.waitForExistence(timeout: 6))
        previewFixture(["history": "branch-hide"])
        XCTAssertTrue(removed.waitForNonExistence(timeout: 8))
        snapshot("live-branch-after-removal")
        // The list preserves the nearest surviving row when reading history.
        if !latest.isHittable {
            let bottom = app.buttons["滚动到最新消息"]
            XCTAssertTrue(bottom.waitForExistence(timeout: 5))
            bottom.tap()
        }
        XCTAssertTrue(latest.waitForExistence(timeout: 6))
        XCTAssertTrue(latest.isHittable)
        app.buttons["打开侧边面板"].tap()
        let original = app.buttons["directory-user-inherited-event-user-0"]
        XCTAssertTrue(original.waitForExistence(timeout: 6))
        XCTAssertFalse(reply.exists)
        original.tap()
        XCTAssertTrue(app.staticTexts["查看路线版本"].waitForExistence(timeout: 6))
        XCTAssertFalse(removed.exists)
    }

    func testDirectoryResolvesRepeatedItemIDsAndDropsOnlyTheWithdrawnTurn() {
        continueAfterFailure = false
        previewFixture(["history": "route-reuse"])
        defer { previewFixture(["history": "reset"]) }
        let app = XCUIApplication()
        app.launchArguments = ["--ui-live-history", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["CLOUDEX_TEST_PROFILE_ID"] = UUID().uuidString
        app.launch()
        let row = conversationRow("复查南北路线", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(app.staticTexts["车站 14 坐标已核对。"].waitForExistence(timeout: 8))
        app.buttons["打开侧边面板"].tap()
        let field = app.descendants(matching: .any).matching(identifier: "directory-search").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("south-loop")
        let answer = app.buttons.matching(identifier: "directory-assistant-route-answer")
        let south = answer.matching(NSPredicate(format: "label CONTAINS %@", "south-loop")).firstMatch
        let north = answer.matching(NSPredicate(format: "label CONTAINS %@", "north-loop")).firstMatch
        XCTAssertTrue(south.waitForExistence(timeout: 8))
        XCTAssertTrue(north.waitForNonExistence(timeout: 5))
        south.tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        let target = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "南线可以通行")).firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: 8))
        XCTAssertTrue(target.isHittable)
        previewFixture(["history": "route-hide"])
        // An unchanged latest page still invalidates this old search window.
        XCTAssertTrue(target.waitForNonExistence(timeout: 8))
        app.buttons["打开侧边面板"].tap()
        XCTAssertTrue(south.waitForExistence(timeout: 8))
        XCTAssertFalse(north.exists)
        south.tap()
        XCTAssertTrue(target.waitForExistence(timeout: 8))
        XCTAssertTrue(target.isHittable)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "北线需要重新测量")).firstMatch.exists)
    }

    func testAnotherInputInTheSameTurnRetiresTheEditButton() {
        continueAfterFailure = false
        previewFixture(["history": "reset"])
        defer { previewFixture(["history": "reset"]) }
        let app = XCUIApplication()
        app.launchArguments = ["--ui-live-history", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let parent = conversationRow("优化离线地图", in: app)
        XCTAssertTrue(parent.waitForExistence(timeout: 10))
        parent.tap()
        let edit = app.buttons["edit-message-map-event-user-0"]
        XCTAssertTrue(edit.waitForExistence(timeout: 6))
        previewFixture(["history": "steer"])
        XCTAssertTrue(app.staticTexts["还要检查省电模式下的下载。"].waitForExistence(timeout: 6))
        XCTAssertTrue(edit.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["edit-message-map-event-user-2"].exists)
        snapshot("live-steer-no-unsafe-edit")
    }

    func testDirectoryUpdatesWhileSteeringTheSameTurn() {
        continueAfterFailure = false
        let initial = previewFixture(["history": "reset"])["indexReads"] as? Int
        defer { previewFixture(["history": "reset"]) }
        let app = XCUIApplication()
        app.launchArguments = ["--ui-live-history", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let parent = conversationRow("优化离线地图", in: app)
        XCTAssertTrue(parent.waitForExistence(timeout: 10))
        parent.tap()
        XCTAssertTrue(app.buttons["subagent-summary"].waitForExistence(timeout: 5))
        app.buttons["打开侧边面板"].tap()
        let first = app.buttons["directory-user-map-event-user-0"]
        let steer = app.buttons["directory-user-map-event-user-2"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertFalse(steer.exists)
        previewFixture(["history": "steer"])
        XCTAssertTrue(steer.waitForExistence(timeout: 6))
        XCTAssertTrue(steer.label.contains("省电模式"))
        XCTAssertTrue(first.exists)
        previewFixture(["history": "steer-complete"])
        let answer = app.buttons["directory-assistant-map-event-agent-3"]
        XCTAssertTrue(answer.waitForExistence(timeout: 6))
        XCTAssertTrue(first.exists && steer.exists)
        XCTAssertFalse(app.buttons["directory-assistant-map-event-agent-1"].exists)
        XCTAssertEqual(previewFixture()["indexReads"] as? Int, initial)
        snapshot("live-directory-steer")
        steer.tap()
        XCTAssertTrue(app.staticTexts["还要检查省电模式下的下载。"].waitForExistence(timeout: 5))
    }

    func testUnreadInboxFindsTheFirstReplyWithoutOverwritingAnotherDevice() {
        continueAfterFailure = false
        previewFixture(["history": "reset"])
        previewFixture(["history": "directory", "readStates": "reset"])
        defer { previewFixture(["history": "reset", "readStates": "off"]) }
        let app = XCUIApplication()
        app.launchArguments = ["--ui-live-history", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let parent = conversationRow("地图发布记录", in: app)
        let unread = app.buttons["recent-filter-unread"]
        func expectCount(_ count: String) {
            let condition = NSPredicate(format: "value == %@", count)
            wait(for: [XCTNSPredicateExpectation(predicate: condition, object: unread)], timeout: 5)
        }
        func choose(_ label: String) {
            XCTAssertTrue(parent.waitForExistence(timeout: 5))
            parent.press(forDuration: 0.9)
            let item = app.buttons[label].firstMatch
            XCTAssertTrue(item.waitForExistence(timeout: 5))
            if label == "标为已读", app.buttons["从首条未读打开"].exists { snapshot("live-unread-menu") }
            item.tap()
        }
        XCTAssertTrue(parent.waitForExistence(timeout: 10))
        app.buttons["recent-toggle"].tap()
        XCTAssertTrue(unread.waitForExistence(timeout: 5))
        expectCount("1")
        unread.tap()
        XCTAssertFalse(conversationRow("优化离线地图", in: app).exists)
        snapshot("live-unread")
        parent.tap()
        let earliest = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "隧道恢复成功")).firstMatch
        XCTAssertTrue(earliest.waitForExistence(timeout: 8))
        XCTAssertTrue(earliest.isHittable)
        let list = app.collectionViews["chat-history"].firstMatch
        XCTAssertGreaterThanOrEqual(earliest.frame.minY, list.frame.minY - 1, "The first line must be visible after self-sizing")
        XCTAssertEqual(previewFixture()["readWrites"] as? Int, 0)
        snapshot("live-unread-first")
        app.buttons["滚动到最新消息"].tap()
        XCTAssertTrue(app.staticTexts["第 16 轮检查通过。"].waitForExistence(timeout: 8))
        returnToConversationList(in: app)
        expectCount("1")
        previewFixture(["readStates": "offline"])
        let retry = app.buttons["refresh-read-states"]
        XCTAssertTrue(retry.waitForExistence(timeout: 5))
        XCTAssertTrue(parent.exists)
        XCTAssertFalse(conversationRow("优化离线地图", in: app).exists)
        expectCount("1")
        snapshot("live-unread-stale")
        previewFixture(["readStates": "resume"])
        if retry.exists { retry.tap() }
        XCTAssertTrue(retry.waitForNonExistence(timeout: 5))
        XCTAssertEqual(previewFixture()["readWrites"] as? Int, 0)
        previewFixture(["readStates": "conflict"])
        choose("标为已读")
        XCTAssertTrue(app.alerts["未读标记"].waitForExistence(timeout: 5))
        XCTAssertEqual(previewFixture()["readWrites"] as? Int, 1)
        app.alerts.buttons["好"].tap()
        expectCount("1")
        choose("标为已读")
        expectCount("0")
        XCTAssertTrue(app.staticTexts["没有未读对话"].waitForExistence(timeout: 5))
        app.buttons["显示全部对话"].tap()
        choose("标为未读")
        expectCount("1")
        XCTAssertEqual(previewFixture()["readWrites"] as? Int, 3)
        previewFixture(["readStates": "elsewhere"])
        expectCount("0")
        XCTAssertEqual(previewFixture()["readWrites"] as? Int, 3)

        // Losing stream continuity must discard old account data without
        // quietly changing a user's filter to "all" while it revalidates.
        unread.tap()
        XCTAssertTrue(app.staticTexts["没有未读对话"].waitForExistence(timeout: 5))
        XCTAssertTrue(unread.isSelected)
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5)
                      || app.state == .runningBackgroundSuspended)
        previewFixture(["readStates": "new-reply"])
        app.activate()
        expectCount("1")
        XCTAssertTrue(unread.isSelected)
        XCTAssertTrue(parent.waitForExistence(timeout: 5))
        XCTAssertFalse(conversationRow("优化离线地图", in: app).exists)
        XCTAssertEqual(previewFixture()["readWrites"] as? Int, 3)
    }

    func testDirectoryFindsAndJumpsToReplyBeyondLoadedHistory() {
        continueAfterFailure = false
        previewFixture(["history": "directory"])
        defer { previewFixture(["history": "reset"]) }
        let app = XCUIApplication()
        app.launchArguments = ["--ui-live-history", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let parent = conversationRow("地图发布记录", in: app)
        XCTAssertTrue(parent.waitForExistence(timeout: 10))
        parent.tap()
        let latest = app.staticTexts["第 16 轮检查通过。"]
        XCTAssertTrue(latest.waitForExistence(timeout: 8))
        app.buttons["打开侧边面板"].tap()
        let field = app.descendants(matching: .any).matching(identifier: "directory-search").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        let second = app.buttons["directory-bookmark-release2"]
        XCTAssertTrue(second.waitForExistence(timeout: 8))
        snapshot("live-history-directory")
        field.tap()
        field.typeText("tunnel-resumed")
        let reply = app.buttons["directory-assistant-release2-event-agent-1"]
        let match = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "tunnel-resumed"), object: reply)
        wait(for: [match], timeout: 8)
        XCTAssertFalse(app.buttons["directory-bookmark-release1"].exists)
        second.tap()
        XCTAssertEqual(second.label, "移除本机书签")
        snapshot("live-history-find")
        reply.tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        let result = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "隧道恢复成功")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 8))
        XCTAssertTrue(result.isHittable)
        snapshot("live-history-jump")
        app.buttons["打开侧边面板"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("map-power")
        XCTAssertTrue(app.staticTexts["没有匹配的消息"].waitForExistence(timeout: 8))
        let reads = previewFixture(["history": "next-release"])["indexReads"] as? Int ?? 0
        // Keep reading the old window while the host starts a turn in the latest window.
        let original = app.buttons["directory-user-release17-event-user-0"]
        let extra = app.buttons["directory-user-release17-event-user-1"]
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline && (previewFixture()["indexReads"] as? Int ?? 0) == reads {
            Thread.sleep(forTimeInterval: 0.1)
        }
        let loaded = previewFixture(["history": "release-steer"])["indexReads"] as? Int
        XCTAssertGreaterThan(loaded ?? 0, reads)
        XCTAssertTrue(extra.waitForExistence(timeout: 8))
        XCTAssertTrue(original.exists)
        XCTAssertEqual(previewFixture()["indexReads"] as? Int, loaded)
        app.buttons["关闭侧边面板"].tap()
        app.buttons["滚动到最新消息"].tap()
        XCTAssertTrue(latest.waitForExistence(timeout: 8))
        app.buttons["打开侧边面板"].tap()
        let filter = app.buttons["directory-bookmarks"]
        XCTAssertTrue(filter.waitForExistence(timeout: 5))
        filter.tap()
        XCTAssertTrue(second.waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["directory-bookmark-release1"].exists)
        second.tap()
        XCTAssertTrue(app.staticTexts["暂无书签"].waitForExistence(timeout: 5))
    }

    func testLiveApprovalReceiptsKeepDistinctCommandsAfterReopen() {
        continueAfterFailure = false
        previewFixture(["history": "checkpoint", "readStates": "reset"])
        let app = XCUIApplication()
        defer {
            app.terminate()
            previewFixture(["checkpoint": "off"])
            previewFixture(["readStates": "off", "history": "reset"])
        }
        app.launchArguments = ["--ui-live-history", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["CLOUDEX_TEST_PROFILE_ID"] = UUID().uuidString
        app.launch()
        let parent = conversationRow("更新步道索引", in: app)
        XCTAssertTrue(parent.waitForExistence(timeout: 10))
        parent.tap()
        XCTAssertTrue(app.textViews["message-input"].waitForExistence(timeout: 8))
        let allow = app.buttons["仅允许本次"]
        let deny = app.buttons["拒绝本次"]
        let receipts = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "execution-toggle-approval-"))
        let accepted = receipts.matching(NSPredicate(format: "label CONTAINS %@", "已允许")).firstMatch
        let declined = receipts.matching(NSPredicate(format: "label CONTAINS %@", "已禁止")).firstMatch
        let original = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@",
            "npm run maps:index", "/ui/City Atlas/Index")).firstMatch
        let cleanup = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@",
            "npm run maps:clean", "/ui/City Atlas/Cache")).firstMatch

        previewFixture(["checkpoint": "index"])
        XCTAssertTrue(allow.waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["npm run maps:index"].exists)
        XCTAssertFalse(app.buttons["本会话允许"].exists)
        allow.tap()
        XCTAssertTrue(accepted.waitForExistence(timeout: 6))
        XCTAssertTrue(allow.waitForNonExistence(timeout: 5))
        accepted.tap()
        XCTAssertTrue(original.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["请在电脑端核对任务状态。"].exists)
        snapshot("live-approval-receipt")
        accepted.tap()
        XCTAssertTrue(original.waitForNonExistence(timeout: 5))

        previewFixture(["checkpoint": "clean"])
        XCTAssertTrue(deny.waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["npm run maps:clean"].exists)
        XCTAssertTrue(app.buttons["取消任务"].exists)
        deny.tap()
        XCTAssertTrue(declined.waitForExistence(timeout: 6))
        XCTAssertEqual(receipts.count, 2)
        XCTAssertEqual(previewFixture()["decisions"] as? [String], ["accept", "decline"])
        app.terminate()
        app.launch()
        XCTAssertTrue(parent.waitForExistence(timeout: 10))
        parent.tap()
        XCTAssertTrue(declined.waitForExistence(timeout: 8))
        XCTAssertTrue(accepted.exists)
        XCTAssertEqual(receipts.count, 2)
        declined.tap()
        XCTAssertTrue(cleanup.waitForExistence(timeout: 5))
        XCTAssertFalse(original.exists)
        snapshot("live-approval-reopened")
        XCTAssertTrue(deny.waitForNonExistence(timeout: 5))
        XCTAssertEqual(previewFixture()["decisions"] as? [String], ["accept", "decline"])
    }

    func testOptionalAndBlockingQuestionsStayWithTheirSubagents() {
        continueAfterFailure = false
        previewFixture(["history": "reset", "readStates": "reset", "question": "reset"])
        let app = XCUIApplication()
        defer {
            app.terminate()
            previewFixture(["question": "off"])
            previewFixture(["readStates": "off"])
        }
        app.launchArguments = ["--ui-live-history", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["CLOUDEX_TEST_PROFILE_ID"] = UUID().uuidString
        app.launch()
        let parent = conversationRow("优化离线地图", in: app)
        XCTAssertTrue(parent.waitForExistence(timeout: 10))
        parent.tap()
        let composer = app.textViews["message-input"]
        XCTAssertTrue(composer.waitForExistence(timeout: 8))
        composer.tap()
        composer.typeText("draft")
        previewFixture(["question": "optional"])
        let optional = app.buttons["answer-request-261"]
        let required = app.buttons["answer-request-262"]
        let submit = app.buttons["提交"]
        let later = app.buttons["稍后"]
        XCTAssertTrue(optional.waitForExistence(timeout: 6))
        XCTAssertTrue(optional.label.contains("断点续传") && optional.label.contains("可稍后回答"))
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        XCTAssertFalse(submit.exists)
        composer.typeText("!")
        XCTAssertEqual(composer.value as? String, "draft!")
        snapshot("question-optional-draft")
        optional.tap()
        XCTAssertTrue(later.waitForExistence(timeout: 5))
        XCTAssertFalse(submit.isEnabled)
        let choice = app.buttons["question-choice-route-0"]
        let custom = app.descendants(matching: .any).matching(identifier: "question-answer-route").firstMatch
        XCTAssertTrue(custom.waitForExistence(timeout: 5))
        custom.tap()
        custom.typeText("Earlier")
        choice.tap()
        XCTAssertTrue(choice.isSelected && submit.isEnabled)
        app.buttons["或输入其他回答"].tap()
        XCTAssertTrue(custom.waitForExistence(timeout: 5))
        XCTAssertEqual(custom.value as? String, "Earlier")
        later.tap()
        XCTAssertTrue(later.waitForNonExistence(timeout: 5))

        previewFixture(["question": "required"])
        XCTAssertTrue(app.staticTexts["校验时可以使用哪些网络？"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["资源校验"].exists)
        XCTAssertFalse(submit.isEnabled)
        XCTAssertFalse(custom.exists)
        choice.tap()
        XCTAssertTrue(choice.isSelected && submit.isEnabled)
        snapshot("question-choice")
        later.tap()
        XCTAssertTrue(required.waitForExistence(timeout: 5))
        XCTAssertTrue(optional.isHittable && required.isHittable)
        XCTAssertLessThanOrEqual(optional.frame.maxY, required.frame.minY, "Question hit areas must not overlap")
        XCTAssertGreaterThanOrEqual(min(optional.frame.height, required.frame.height), 44)
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        let answer = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "收藏的路线保存在本机")).firstMatch
        XCTAssertTrue(answer.isHittable)
        XCTAssertGreaterThanOrEqual(answer.frame.minY, app.buttons["subagent-summary"].frame.maxY + 4)
        XCTAssertLessThanOrEqual(answer.frame.maxY, optional.frame.minY)
        snapshot("question-inbox")
        optional.tap()
        XCTAssertTrue(later.waitForExistence(timeout: 5))
        XCTAssertTrue(custom.waitForExistence(timeout: 5))
        XCTAssertEqual(custom.value as? String, "Earlier")
        choice.tap()
        // Same numeric request and field IDs, but the user's old answer cannot carry over.
        previewFixture(["question": "replace"])
        XCTAssertTrue(later.waitForNonExistence(timeout: 6))
        XCTAssertTrue(optional.waitForExistence(timeout: 5))
        optional.tap()
        XCTAssertTrue(app.staticTexts["优先下载哪个区域？"].waitForExistence(timeout: 5))
        XCTAssertFalse(submit.isEnabled)
        XCTAssertFalse(choice.exists)
        XCTAssertNotEqual(custom.value as? String, "Earlier")
        custom.tap()
        custom.typeText("West")
        submit.tap()
        XCTAssertTrue(optional.waitForNonExistence(timeout: 6))
        XCTAssertTrue(required.waitForExistence(timeout: 5))
        required.tap()
        XCTAssertTrue(choice.waitForExistence(timeout: 5))
        XCTAssertTrue(choice.isSelected)
        submit.tap()
        XCTAssertTrue(required.waitForNonExistence(timeout: 6))
        XCTAssertTrue(later.waitForNonExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "draft!")
        let stats = previewFixture()
        XCTAssertEqual(stats["questionWrites"] as? Int, 2)
        XCTAssertEqual(stats["correctAnswers"] as? Int, 2)
    }

    func testWorkspaceMessageSearchReplacesResultsAndJumpsToOlderReply() {
        continueAfterFailure = false
        previewFixture(["history": "route-reuse"])
        let app = XCUIApplication()
        defer { app.terminate(); previewFixture(["history": "reset"]) }
        app.launchArguments = ["--ui-live-history", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["CLOUDEX_TEST_PROFILE_ID"] = UUID().uuidString
        app.launch()
        let field = app.textFields["搜索对话"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        let north = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "北线需要重新测量")).firstMatch
        let south = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "南线可以通行")).firstMatch
        field.typeText("north-loop")
        XCTAssertTrue(north.waitForExistence(timeout: 8))
        XCTAssertFalse(south.exists)
        replaceText(field, with: "south-loop")
        // The second query is deliberately slow. Old snippets must disappear immediately.
        XCTAssertFalse(north.exists)
        XCTAssertTrue(south.waitForExistence(timeout: 8))
        XCTAssertFalse(north.exists)
        snapshot("workspace-search-messages")
        south.tap()
        let target = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "南线可以通行")).firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: 8))
        XCTAssertTrue(target.isHittable)
        XCTAssertFalse(app.buttons["退出搜索"].exists)
    }

    func testUnconfirmedApprovalChecksStatusBeforeAnotherDecision() {
        continueAfterFailure = false
        defer { previewFixture(["reset": true]) }
        for mode in ["retry", "lost"] {
            previewFixture(["reset": true, "approval": mode])
            let app = XCUIApplication()
            app.launchArguments = ["--ui-fixture", "--ui-workspace-fixture", "--ui-human-review",
                                   "--ui-approval-fixture", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
            app.launch()
            let pending = conversationRow("更新离线地图资源", in: app)
            XCTAssertTrue(pending.waitForExistence(timeout: 10))
            pending.tap()
            let allow = app.buttons["仅允许本次"]
            let check = app.buttons["核对请求"]
            XCTAssertTrue(allow.waitForExistence(timeout: 8))
            allow.tap()
            XCTAssertTrue(check.waitForExistence(timeout: 8))
            XCTAssertFalse(allow.exists)
            XCTAssertFalse(app.buttons["本会话允许"].exists)
            XCTAssertEqual(previewFixture()["approvalWrites"] as? Int, 1)
            if mode == "retry" {
                snapshot("approval-recovery")
                app.buttons["连接设置"].tap()
                XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))
                app.buttons["完成"].firstMatch.tap()
                XCTAssertTrue(check.waitForExistence(timeout: 5))
            }
            check.tap()
            XCTAssertTrue(check.waitForNonExistence(timeout: 8))
            XCTAssertEqual(previewFixture()["approvalWrites"] as? Int, 1)
            if mode == "retry" {
                XCTAssertTrue(allow.waitForExistence(timeout: 5))
                allow.tap()
                XCTAssertTrue(allow.waitForNonExistence(timeout: 5))
                XCTAssertEqual(previewFixture()["approvalWrites"] as? Int, 2)
                let receipt = app.buttons["execution-toggle-approval-review-accept"]
                XCTAssertTrue(receipt.waitForExistence(timeout: 5))
                let details = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@ AND label CONTAINS %@",
                    "npm run maps:update", "/ui/City Atlas/Maps", "**/.env")).firstMatch
                XCTAssertFalse(details.exists)
                receipt.tap()
                XCTAssertTrue(details.waitForExistence(timeout: 5))
                snapshot("approval-receipt")
                receipt.tap()
                XCTAssertTrue(details.waitForNonExistence(timeout: 5))
                XCTAssertEqual(previewFixture()["approvalWrites"] as? Int, 2)
            } else {
                let result = app.alerts["这项请求已不在待审批列表中"]
                XCTAssertTrue(result.waitForExistence(timeout: 5))
                XCTAssertFalse(allow.exists)
                XCTAssertTrue(result.staticTexts["没有再次提交。请在电脑端核对执行结果。"].exists)
                snapshot("approval-no-longer-pending")
                result.buttons["好"].tap()
                XCTAssertTrue(app.staticTexts["请在电脑端核对任务状态。"].waitForExistence(timeout: 5))
                XCTAssertFalse(app.staticTexts["请在电脑端查看待处理请求。"].exists)
                XCTAssertFalse(app.buttons["execution-toggle-approval-review-accept"].exists)
                XCTAssertEqual(previewFixture()["approvalWrites"] as? Int, 1)
            }
            XCTAssertFalse(app.staticTexts["此操作需单独确认"].exists)
            XCTAssertFalse(check.exists)
            XCTAssertTrue(app.textViews["message-input"].isHittable)
            snapshot("approval-reconciled-" + mode)
            app.terminate()
        }
    }

    func testHumanReviewShowsScopeWithoutSessionChoice() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-workspace-fixture", "--ui-human-review",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let pending = conversationRow("更新离线地图资源", in: app)
        XCTAssertTrue(pending.waitForExistence(timeout: 10))
        pending.tap()
        XCTAssertTrue(app.staticTexts["此操作需单独确认"].waitForExistence(timeout: 8))
        let permissions = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@ AND label CONTAINS %@",
            "访问网络", "/ui/City Atlas/Maps", "**/.env")).firstMatch
        XCTAssertTrue(permissions.isHittable)
        XCTAssertTrue(app.buttons["仅允许本次"].isHittable)
        XCTAssertTrue(app.buttons["拒绝本次"].isHittable)
        XCTAssertTrue(app.buttons["取消任务"].isHittable)
        XCTAssertFalse(app.buttons["本会话允许"].exists)
        let mode = app.buttons["切换执行模式"]
        XCTAssertTrue(mode.isHittable)
        XCTAssertTrue(app.buttons["停止本轮"].isHittable)
        XCTAssertFalse(app.buttons["停止任务"].exists)
        snapshot("workspace-human-review")
        mode.tap()
        XCTAssertTrue(app.buttons["手动审批"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["替我审批"].isHittable)
        snapshot("workspace-review-modes")
    }

    func testWorkspacePendingSearchAndNewConversation() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-workspace-fixture", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let atlas = app.buttons["展开City Atlas"]
        XCTAssertTrue(atlas.waitForExistence(timeout: 10))
        XCTAssertTrue((atlas.value as? String)?.contains("1 待处理") == true)
        let pending = conversationRow("更新离线地图资源", in: app)
        let active = conversationRow("断线后恢复对话", in: app)
        XCTAssertLessThan(pending.frame.minY, active.frame.minY)
        pending.tap()
        XCTAssertTrue(app.staticTexts["需要下载最新路网，更新离线地图。"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["允许"].isHittable)
        XCTAssertTrue(app.buttons["拒绝本次"].isHittable)
        XCTAssertFalse(app.staticTexts["正在回复"].exists)
        snapshot("workspace-approval")
        returnToConversationList(in: app)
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
        XCTAssertFalse(app.buttons["拒绝本次"].exists)
        XCTAssertFalse(app.staticTexts["npm run maps:update"].exists)
        snapshot("workspace-new-conversation")

        returnToConversationList(in: app)
        let menu = app.buttons["new-conversation-menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        menu.tap()
        app.buttons["无项目"].tap()
        let input = app.textViews["message-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        input.typeText("draft")
        app.buttons["添加附件"].tap()
        app.buttons["电脑文件"].tap()
        XCTAssertTrue(app.staticTexts["请先选择一个项目"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["重新读取"].exists)
        XCTAssertTrue(app.staticTexts["选取附件不会更改对话的工作目录。"].exists)
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "/ui/Notes")).firstMatch.exists)
        XCTAssertFalse(app.buttons["workspace-folder-back"].exists)
        snapshot("workspace-no-project")
        app.buttons["取消"].firstMatch.tap()
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, "draft")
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
        conversationRow("断线后恢复对话", in: app).tap()
        XCTAssertTrue(app.textViews["message-input"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.textViews["message-input"].isHittable)
        let question = app.descendants(matching: .any)["message-workspace-user"].firstMatch
        XCTAssertTrue(question.waitForExistence(timeout: 5))
        let mode = app.buttons["Change Execution Mode"]
        let model = app.buttons["Change Model and Effort"]
        XCTAssertTrue(mode.isHittable && model.isHittable)
        XCTAssertLessThanOrEqual(mode.frame.maxX, app.frame.maxX - 16)
        XCTAssertLessThanOrEqual(mode.frame.maxY, model.frame.minY + 1)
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
            conversationRow("布局回归 CV", in: app).tap()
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
        conversationRow("布局回归 CV", in: app).tap()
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
        conversationRow("滚动回归 0", in: app).tap()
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
        returnToConversationList(in: app)
        newConversation(in: "City Atlas")
        XCTAssertFalse(review.exists)
        returnToConversationList(in: app)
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
        conversationRow("布局回归 CV", in: app).tap()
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
        conversationRow("布局回归 CV", in: app).tap()
        app.buttons["模拟连续回复"].tap()
        returnToConversationList(in: app)
        app.buttons["展开Calcu"].tap()
        conversationRow("布局回归 Calcu", in: app).tap()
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
        conversationRow("布局回归 CV", in: app).tap()
        app.buttons["模拟连续回复"].tap()
        let partial = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@ AND NOT label CONTAINS %@", "流式输出：文", "终态已到达")).firstMatch
        XCTAssertTrue(partial.waitForExistence(timeout: 3), "Continuous 10 ms deltas must publish before the stream ends")
        XCTAssertTrue(app.buttons["流式进行中"].exists)
        let expected = "流式输出：" + String(repeating: "文", count: 500) + "终态已到达"
        let terminal = app.staticTexts.matching(NSPredicate(format: "label == %@", expected)).firstMatch
        XCTAssertTrue(terminal.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["模拟连续回复"].exists)
        snapshot("streaming-final-markdown")
    }

    func testBottomRemainsVisibleAfterRepeatedFlicks() {
        let app = scrollingApp(extraArguments: ["--ui-uneven-fixture"])
        app.buttons["展开CV"].tap()
        conversationRow("滚动回归 0", in: app).tap()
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
        conversationRow("滚动回归 0", in: app).tap()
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

    private func openMarkdownTables(_ extra: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-workspace-fixture", "--ui-tables-fixture",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"] + extra
        app.launch()
        let parent = conversationRow("断线后恢复对话", in: app)
        XCTAssertTrue(parent.waitForExistence(timeout: 10))
        parent.tap()
        XCTAssertTrue(app.staticTexts["对话名称"].waitForExistence(timeout: 7))
        return app
    }

    func testMarkdownTablesFitTheMessageAndWideTablesScroll() {
        let app = openMarkdownTables()
        let chat = app.collectionViews["chat-history"]
        let width = chat.frame.width - 32
        let capacity = max(1, Int(width / 112))
        snapshot("markdown-tables")
        for titles in [["数据", "恢复方式"], ["项目名", "已缓存", "待同步"]] where titles.count <= capacity {
            let start = app.staticTexts[titles[0]].frame.minX
            let step = width / CGFloat(titles.count)
            for (column, title) in titles.enumerated() {
                let label = app.staticTexts[title]
                XCTAssertTrue(label.isHittable)
                XCTAssertEqual(label.frame.minX, start + CGFloat(column) * step, accuracy: 2)
                XCTAssertLessThanOrEqual(label.frame.maxX, chat.frame.maxX - 16)
            }
        }
        let wrapped = app.staticTexts["保留在这台手机上，重新打开对话后可以继续编辑。"]
        if width < 440 { XCTAssertGreaterThan(wrapped.frame.height, 35) }
        XCTAssertLessThan(wrapped.frame.maxY, app.staticTexts["阅读进度"].frame.minY)
        let last = app.staticTexts["已恢复"].firstMatch
        guard capacity < 4 else {
            XCTAssertTrue(last.isHittable)
            return
        }
        let wide = app.scrollViews.containing(.staticText, identifier: "对话名称").firstMatch
        XCTAssertEqual(wide.identifier, "markdown-wide-table")
        XCTAssertFalse(last.isHittable)
        let head = app.staticTexts["对话名称"].frame
        XCTAssertEqual(head.minX, app.staticTexts["数据"].frame.minX, accuracy: 1)
        if capacity == 3 { XCTAssertTrue(app.staticTexts["重试次数"].isHittable) }
        for _ in 0..<3 where !last.isHittable { wide.swipeLeft() }
        XCTAssertTrue(last.isHittable)
        if capacity == 3 {
            XCTAssertEqual(app.staticTexts["连接线路"].frame.minX, head.minX, accuracy: 2)
            XCTAssertEqual(app.staticTexts["最终状态"].frame.minX, app.staticTexts["待同步"].frame.minX, accuracy: 2)
        }
        snapshot("markdown-tables-scrolled")
        for _ in 0..<3 where !app.staticTexts["对话名称"].isHittable { wide.swipeRight() }
        XCTAssertEqual(app.staticTexts["对话名称"].frame.minX, head.minX, accuracy: 2)
    }

    func testMarkdownColumnAlignmentAndLiteralPipes() {
        let app = openMarkdownTables(["--ui-aligned-tables"])
        let frame = app.collectionViews["chat-history"].frame
        // 16 pt message inset and 10 pt padding inside each cell.
        for (labels, anchor, expected) in [
            (["对话名称", "读书笔记"], \CGRect.minX, frame.minX + 26),
            (["当前进度", "校验中", "已完成"], \CGRect.midX, frame.midX),
            (["待同步", "128 条", "2 条", "0 条"], \CGRect.maxX, frame.maxX - 26)
        ] {
            for label in labels {
                let value = app.staticTexts[label]
                XCTAssertTrue(value.isHittable, label)
                XCTAssertEqual(value.frame[keyPath: anchor], expected, accuracy: 2, label)
            }
        }
        let prefix = app.staticTexts["sync|"]
        let command = app.staticTexts["grep sync app.log | wc -l"]
        XCTAssertTrue(prefix.isHittable && command.isHittable)
        XCTAssertEqual(prefix.frame.minX, command.frame.minX, accuracy: 2)
        snapshot("markdown-tables-aligned")
    }

    func testMarkdownWideTableAtLargeType() {
        let app = openMarkdownTables(["--ui-dark-fixture", "-UIPreferredContentSizeCategoryName",
                                      "UICTContentSizeCategoryAccessibilityM"])
        let wide = app.scrollViews.containing(.staticText, identifier: "对话名称").firstMatch
        let last = app.staticTexts["已恢复"].firstMatch
        if !last.isHittable {
            XCTAssertTrue(wide.isHittable)
            for _ in 0..<4 where !last.isHittable { wide.swipeLeft() }
        }
        XCTAssertTrue(last.isHittable)
        XCTAssertGreaterThan(last.frame.height, 24)
        snapshot("markdown-tables-large")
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
        conversationRow("滚动回归 0", in: app).tap()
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
        conversationRow("布局回归 CV", in: app).tap()

        let input = app.descendants(matching: .any).matching(identifier: "message-input").firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        let attachment = app.buttons["添加附件"]
        let voice = app.buttons["开始语音输入"]
        let model = app.buttons["切换模型和推理强度"]
        let mode = app.buttons["切换执行模式"]
        for control in [attachment, voice, model, mode, app.buttons["发送消息"]] {
            XCTAssertTrue(control.isHittable)
            XCTAssertGreaterThanOrEqual(control.frame.height, 43.5, control.label)
            XCTAssertGreaterThanOrEqual(control.frame.width, 43.5, control.label)
        }
        XCTAssertEqual(model.frame.midY, mode.frame.midY, accuracy: 2)
        XCTAssertEqual(attachment.frame.midY, voice.frame.midY, accuracy: 3)
        XCTAssertEqual(attachment.frame.midY, model.frame.midY, accuracy: 3)
        XCTAssertLessThan(attachment.frame.maxY, input.frame.minY + 2)
        XCTAssertLessThanOrEqual(app.collectionViews["chat-history"].frame.maxY, attachment.frame.minY)
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "attachment-thumbnail").firstMatch.exists)
        snapshot("chat-attachment")

        let screen = app.frame
        let restingBottom = input.frame.maxY
        let keyboard = app.keyboards.firstMatch
        input.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        let longText = String(repeating: "Long input stays within five lines.\n", count: 12)
        input.typeText(longText)
        XCTAssertEqual(input.value as? String, longText)
        snapshot("chat-long-input-before-geometry-check")
        XCTAssertLessThan(input.frame.height, 170)
        let keyboardBounds = keyboard.frame.intersection(screen)
        if keyboardBounds.isEmpty {
            XCTAssertEqual(input.frame.maxY, restingBottom, accuracy: 2)
        } else {
            XCTAssertLessThanOrEqual(input.frame.maxY, keyboardBounds.minY + 2)
        }
        XCTAssertLessThan(attachment.frame.maxY, input.frame.minY + 2)
        XCTAssertLessThanOrEqual(app.collectionViews["chat-history"].frame.maxY, attachment.frame.minY)
        snapshot("chat-long-input-keyboard")

        let chat = app.collectionViews["chat-history"]
        print("UI_GEOMETRY chat=\(chat.frame) input=\(input.frame) toolbar=\(attachment.frame) app=\(screen) keyboard=\(keyboard.frame)")
        let x = (chat.frame.midX - screen.minX) / screen.width
        chat.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.95)))
        snapshot("chat-after-keyboard-drag")
        // iPad can keep a keyboard accessibility element entirely offscreen.
        // Check its visible bounds and that the composer has reclaimed the space.
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (!keyboard.exists || keyboard.frame.intersection(screen).isEmpty)
                && abs(input.frame.maxY - restingBottom) <= 2
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
        XCTAssertEqual(input.value as? String, longText)
        XCTAssertLessThan(input.frame.height, 170)
        snapshot("chat-long-input-dismissed")
        input.tap()
        let refocused = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard keyboard.exists else { return false }
            let reopened = keyboard.frame.intersection(screen)
            if reopened.isEmpty { return keyboardBounds.isEmpty && abs(input.frame.maxY - restingBottom) <= 2 }
            return input.frame.maxY <= reopened.minY + 2
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [refocused], timeout: 5), .completed)
        snapshot("chat-long-input-refocused")
        input.typeText("7")
        let edited = input.value as? String
        XCTAssertEqual(edited?.count, longText.count + 1)
        XCTAssertEqual(edited?.replacingOccurrences(of: "7", with: ""), longText)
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
        conversationRow("布局回归 CV", in: app).tap()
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
        let mode = app.buttons["切换执行模式"]
        XCTAssertTrue(mode.isHittable && menu.isHittable)
        XCTAssertLessThanOrEqual(mode.frame.maxX, app.frame.maxX - 16)
        XCTAssertLessThanOrEqual(menu.frame.maxX, app.frame.maxX - 16)
        snapshot("model-speed-selected")
        menu.tap()
        app.buttons["模型"].tap()
        app.buttons["GPT-6-Sol"].tap()
        XCTAssertEqual(menu.value as? String, "6-Sol · 中")
        menu.tap()
        XCTAssertTrue(app.buttons["推理强度"].exists)
        XCTAssertFalse(app.buttons["响应速度"].exists)
    }
}

import Foundation

// swiftc -O -parse-as-library -target arm64-apple-macosx14.0 apps/ios-native/CloudexNative/MarkdownRendering.swift docs/bugfix/probes/markdown-rendering.swift -o /tmp/cloudex-markdown-check
@main
struct MarkdownRenderingCheck {
    private static func checkTables() async throws {
        let source = #"""
        # 标题

        名称 | 操作 | 序号
        :--- | :---: | ---:
        转义 | `ls \| sort` | 末尾\|
        奇数 | a\\\|b | 结尾\\|
        偶数\\| ``echo `a` | head`` | 2
        原样 | `a\\|b` | # 标题
        换行 | **上<br/>下** `<br>` | 3
        未闭合 | `shell | # 另一标题

        # 另一标题
        """#
        let document = try await MarkdownRenderer.shared.prepare(source)
        guard case let .paragraph(before) = document.blocks[0].content,
              case let .table(rows, alignments) = document.blocks[1].content,
              case let .paragraph(after) = document.blocks[2].content else { fatalError("Unexpected table boundaries") }
        precondition(alignments == [.leading, .center, .trailing])
        precondition(rows.map { $0.map { String($0.characters) } } == [
            ["名称", "操作", "序号"], ["转义", "ls | sort", "末尾|"],
            ["奇数", "a\\|b", "结尾\\"], ["偶数\\", "echo `a` | head", "2"],
            ["原样", "a\\\\|b", "# 标题"], ["换行", "上\n下 <br>", "3"],
            ["未闭合", "`shell", "# 另一标题"]
        ])
        precondition(rows[1][1].runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
        precondition(String(before.characters) == "标题" && String(after.characters) == "另一标题",
                     "A cell and a paragraph with identical text must not share inline formatting")
        let changed = try await MarkdownRenderer.shared.prepare(source.replacingOccurrences(of: ":---:", with: "---:"))
        guard case let .table(updated, columns) = changed.blocks[1].content else { fatalError() }
        precondition(updated == rows && columns == [.leading, .trailing, .trailing],
                     "Changing alignment alone must invalidate a cached table")
        let sparse = try MarkdownParser.prepare("| A | B | C |\n| :- | - | -: |\n| x || z |")
        guard case let .table(sparseRows, sparseColumns) = sparse.blocks[0].content else { fatalError() }
        precondition(sparseColumns == [.leading, .leading, .trailing] && sparseRows[1].count == 3
                     && sparseRows[1][1].characters.isEmpty)
        let incomplete = try MarkdownParser.prepare("A | B | C\n--- | ---")
        if case .table = incomplete.blocks[0].content { fatalError("An incomplete separator must not shift columns") }
    }

    static func main() async throws {
        let source = "**粗体**与[链接](https://example.com)\n\n> 引用\n\n- 第一项\n- 第二项\n\n```swift\nlet x = 1\n```\n\n| A | B |\n| --- | --- |\n| a\\|b | c<br>d |"
        let document = try await MarkdownRenderer.shared.prepare(source)
        precondition(document.blocks.count == 5)
        guard case let .paragraph(paragraph) = document.blocks[0].content,
              case let .quote(quote) = document.blocks[1].content,
              case let .list(list) = document.blocks[2].content,
              case let .code(code, language) = document.blocks[3].content,
              case let .table(table, columns) = document.blocks[4].content else { fatalError("Lost Markdown block types") }
        precondition(paragraph.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        precondition(paragraph.runs.contains { $0.link == URL(string: "https://example.com") })
        precondition(String(quote.characters) == "引用" && list.count == 2)
        precondition(code == "let x = 1" && language == "swift")
        precondition(table.count == 2 && columns == [.leading, .leading])
        precondition(String(table[1][0].characters) == "a|b" && String(table[1][1].characters) == "c\nd")
        let cached = try await MarkdownRenderer.shared.prepare(source)
        precondition(cached === document, "Unchanged history must reuse prepared output")
        let literal = try await MarkdownRenderer.shared.prepare(source, markdown: false)
        guard case let .paragraph(plain) = literal.blocks[0].content else { fatalError() }
        precondition(String(plain.characters) == source, "User text must remain literal")
        let unfinished = try await MarkdownRenderer.shared.prepare("```swift\nlet x =")
        let finished = try await MarkdownRenderer.shared.prepare("```swift\nlet x = 1\n```\n\n完成")
        precondition(unfinished.blocks.count == 1 && finished.blocks.count == 2)
        guard case let .code(finalCode, _) = finished.blocks[0].content else { fatalError() }
        precondition(finalCode == "let x = 1", "Streaming completion must not reuse an older revision")
        try await checkTables()
        let long = String(repeating: source + "\n\n", count: 100)
        let start = ContinuousClock.now
        let longDocument = try await MarkdownRenderer.shared.prepare(long)
        precondition(longDocument.blocks.count == 500)
        print("Markdown checks passed. Prepared 500 mixed blocks in \(start.duration(to: .now))")
        guard CommandLine.arguments.contains("--measure") else { return }
        // Warm the document once. Each measurement appends new input so a
        // whole-document cache hit cannot hide the cost of streaming updates.
        let samples = [
            ("paragraphs", (0..<500).map { "第 \($0) 轮 **Markdown**，`inline code` 与 [链接](https://example.com)。" }.joined(separator: "\n\n")),
            ("table", "| 名称 | 值 | 单位 |\n| --- | --- | --- |\n" + (0..<400).map { "| 任务\($0) | \($0) | 秒 |" }.joined(separator: "\n")),
            ("list", (0..<1000).map { "- 项目 \($0) 包含一段文字 **和强调**" }.joined(separator: "\n")),
            ("code", "```swift\n" + (0..<4000).map { "    let k\($0) = \($0)" }.joined(separator: "\n") + "\n```\n\n"),
            ("single", String(repeating: "普通的中文文本没有换行", count: 2000)),
        ]
        for (name, prefix) in samples {
            var text = prefix
            _ = try await MarkdownRenderer.shared.prepare(text)
            var timings: [Duration] = []
            for i in 0..<11 {
                text.append("添加 \(i)")
                let begin = ContinuousClock.now
                _ = try await MarkdownRenderer.shared.prepare(text)
                timings.append(begin.duration(to: .now))
            }
            print("\(name) bytes=\(prefix.utf8.count) appendMedian=\(timings.sorted()[timings.count / 2])")
        }
    }
}

import XCTest
@testable import DWSAssistant

final class ActivityMarkdownTests: XCTestCase {
    func testDingTalkOutlineRendersSectionsBulletsEmphasisAndLink() throws {
        let source = """
        【更新通知】查询结果调整
        1. 变更接口
        - **POST /api/order**（兼容 **/api/status**）
        1. 核心调整
        - 成功时返回 **expireTime**；- 等待 **WAIT_PAY**；- 保留原字段。
        1. 文档状态
        - **文档**：已更新（[对接说明](https://example.test/guide) ）。
        """
        let blocks = ActivityMarkdown.blocks(source)
        XCTAssertEqual(blocks.map(\.marker), ["", "1.", "•", "2.", "•", "•", "•", "3.", "•"])
        XCTAssertEqual(blocks.map(\.depth), [0, 0, 1, 0, 1, 1, 1, 0, 1])
        let text = ActivityMarkdown.joined(blocks)
        XCTAssertEqual(text.runs.compactMap { run in
            run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true ? String(text[run.range].characters) : nil
        }, ["POST /api/order", "/api/status", "expireTime", "WAIT_PAY", "文档"])
        let link = try XCTUnwrap(text.runs.first { $0.link != nil })
        XCTAssertEqual(String(text[link.range].characters), "对接说明")
        XCTAssertEqual(link.link?.absoluteString, "https://example.test/guide")
    }

    func testStandardListsCodeAndSeparateOutlinesKeepTheirMeaning() {
        let source = """
        1. 第一项
           - 子项
        2. 第二项

        1. 第三项
        - 参数 `a；- b`；- 结束

        1. 重开
        - 最后

        ```md
        1. **原样**
        - x；- y
        ```
        """
        let blocks = ActivityMarkdown.blocks(source)
        XCTAssertEqual(blocks.map(\.marker), ["1.", "•", "2.", "3.", "•", "•", "1.", "•", ""])
        XCTAssertEqual(blocks[1].depth, 1)
        XCTAssertEqual(String(blocks[4].text.characters), "参数 a；- b；")
        XCTAssertTrue(blocks.last?.isCodeBlock == true)
        XCTAssertEqual(blocks.last.map { String($0.text.characters) }, "1. **原样**\n- x；- y")
    }

    func testPlainWhitespaceAndDiagnosticsStayLiteralAndLinksRequireWebURLs() {
        let plain = "  文本 {0}\n    保留缩进\n\n最后一行"
        XCTAssertEqual(String(ActivityMarkdown.joined(ActivityMarkdown.blocks(plain)).characters), plain)
        let row = Activity(level: "信息", message: "「**群名**」收到新消息", receivedContent: "[文档](https://example.test) [本机](file:///tmp) ![图](https://example.test/p.png)")
        let blocks = row.displayBlocks(in: Locale(identifier: "zh-Hans"))
        XCTAssertEqual(String(blocks[0].text.characters), "「**群名**」收到新消息")
        XCTAssertNil(blocks[0].text.inlinePresentationIntent)
        XCTAssertEqual(blocks[1].text.runs.compactMap(\.link).map(\.absoluteString), ["https://example.test"])
        XCTAssertTrue(blocks[1].text.runs.allSatisfy { $0.imageURL == nil })
    }
}

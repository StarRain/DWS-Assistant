import XCTest
import AssistantCore
@testable import DWSAssistant

final class LocalizationTests: XCTestCase {
    private let english = UILocalizer(locale: Locale(identifier: "en"))
    private let chinese = UILocalizer(locale: Locale(identifier: "zh-Hans"))

    func testChineseDefaultAndLegacyConfiguration() throws {
        XCTAssertEqual(AppLanguage.allCases, [.simplifiedChinese, .english])
        XCTAssertEqual(AssistantConfig().language, .simplifiedChinese)
        XCTAssertEqual(AppLanguage.english.locale.identifier, "en")
        XCTAssertEqual(AppLanguage.simplifiedChinese.locale.identifier, "zh-Hans")
        let old = Data(#"{"schemaVersion":1,"conversations":[],"executablePaths":{}}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(AssistantConfig.self, from: old).language, .simplifiedChinese)
        let automatic = Data(#"{"schemaVersion":1,"conversations":[],"executablePaths":{},"language":"system"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(AssistantConfig.self, from: automatic).language, .simplifiedChinese)
        for language in AppLanguage.allCases {
            var config = AssistantConfig(); config.language = language
            XCTAssertEqual(try JSONDecoder().decode(AssistantConfig.self, from: JSONEncoder().encode(config)), config)
        }
    }

    func testInterpolationDoesNotTranslateOrReinterpretUserContent() {
        let name = "群聊 {1} %s \\ 脚本.sh"
        let message: UIMessage = "删除「\(name)」？"
        XCTAssertEqual(english.text(message), "Delete “\(name)”?")
        XCTAssertEqual(chinese.text(message), "删除「\(name)」？")
        XCTAssertEqual(english.label("new-engine-id"), "new-engine-id")
    }

    func testExistingLogPresentationPreservesNamesAndOriginalText() {
        let original = "「群聊 {0}」回复已确认投递 · AI 生成 1.2 秒 · 发送 0.5 秒"
        XCTAssertEqual(english.diagnostic(original), "“群聊 {0}”: delivery confirmed · AI generation 1.2 sec · sending 0.5 sec")
        XCTAssertEqual(chinese.diagnostic(original), original)
        let cliOutput = "Some external output: 事件通道已就绪"
        XCTAssertEqual(english.diagnostic(cliOutput), cliOutput)
        XCTAssertEqual(english.diagnostic("请填写「用户规则」的规则内容"), "Enter content for “用户规则”")
    }

    func testReceivedActivityFormatsItsBodyWithoutTranslatingItAndReadsLegacyLogs() throws {
        let legacy = Data(#"{"id":"00000000-0000-0000-0000-000000000001","date":0,"level":"信息","message":"「测试群」收到新消息"}"#.utf8)
        var entry = try JSONDecoder().decode(Activity.self, from: legacy)
        let englishHeader = "“测试群”: new message received"
        XCTAssertEqual(entry.displayText(in: english.locale), englishHeader)

        let body = "暂无日志\n  {0} **原文**"
        entry.receivedContent = body
        let visibleBody = "暂无日志\n  {0} 原文"
        XCTAssertEqual(entry.displayText(in: chinese.locale), entry.message + "\n" + visibleBody)
        XCTAssertEqual(entry.displayText(in: english.locale), englishHeader + "\n" + visibleBody)
        XCTAssertEqual(entry.receivedContent, body)

        entry.receivedContent = " \n"
        XCTAssertEqual(entry.displayText(in: english.locale), englishHeader + "\n[No text content]")

        let imageMarker = "[图片消息](mediaId=$test) 注意：如需下载使用dws chat message download-media命令下载"
        entry.receivedContent = imageMarker
        XCTAssertEqual(entry.displayText(in: english.locale), englishHeader + "\n[Image] · Older entry has no message ID")
        entry.receivedContent = "说明文字 " + imageMarker
        XCTAssertEqual(entry.displayText(in: chinese.locale), entry.message + "\n说明文字 " + imageMarker)
    }

    func testTimeoutDiagnosticsTranslateCauseAndKeepNameAndLimit() {
        let title = "My chat {1}"
        let reasons: [ReplyTimeout] = [.executionLimit(seconds: 180), .engineReported(engine: .codex),
            .resultWait(seconds: 190), .messageDelivery(seconds: 45), .cardUpdate(seconds: 8),
            .imageRead(seconds: 45), .cardWaiting(seconds: 60), .cardWaiting(seconds: nil)]
        for reason in reasons {
            let source = reason.logMessage(conversation: title)
            let translated = english.diagnostic(source)
            XCTAssertTrue(translated.hasPrefix("“\(title)”: "))
            XCTAssertNil(translated.range(of: #"[\u4E00-\u9FFF]"#, options: .regularExpression), translated)
            XCTAssertEqual(chinese.diagnostic(source), source)
        }
        let source = ReplyTimeout.executionLimit(seconds: 180).logMessage(conversation: title)
        let translated = english.diagnostic(source)
        XCTAssertTrue(translated.contains("180-second limit configured for this chat"))
        XCTAssertTrue(translated.contains("AI reply settings → Execution timeout"))
    }

    func testCatalogPlaceholdersAndAllOptionLabelsAreTranslated() throws {
        let placeholders = try NSRegularExpression(pattern: #"\{\d+\}"#)
        func tokens(_ text: String) -> [String] {
            placeholders.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { (text as NSString).substring(with: $0.range) }.sorted()
        }
        XCTAssertGreaterThan(UILocalizer.english.count, 300)
        for (key, value) in UILocalizer.english {
            XCTAssertEqual(tokens(key), tokens(value), key)
            XCTAssertFalse(value.isEmpty, key)
            XCTAssertNil(value.range(of: #"[\u4E00-\u9FFF]"#, options: .regularExpression), key)
        }
        let labels = ReplyTrigger.allCases.flatMap { [$0.title, $0.detail] }
            + ReplyFormat.allCases.map(\.title) + ExecutionPermission.allCases.map(\.title)
            + Engine.allCases.flatMap { engine in ExecutionPermission.options(for: engine).flatMap { [$0.title(for: engine), $0.detail(for: engine)] } }
            + AppAppearance.allCases.map(\.title)
        for label in labels where label != "Markdown" {
            XCTAssertNotEqual(english.label(label), label, label)
            XCTAssertEqual(chinese.label(label), label)
        }
    }

    @MainActor
    func testLanguageSwitchPersistsWithoutChangingChatSettingsOrRuntime() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("language-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AssistantModel(directory: directory, authDirectories: [])
        var chat = Conversation(); chat.profile = "corp:user"; chat.stableID = "cid-language"; chat.name = "群聊"
        chat.agent.rules = [AgentRule(name: "保持中文", content: "回答使用中文")]
        var config = model.config; config.conversations = [chat]; config.setupCompleted = true
        try model.persist(config)
        model.personalRunning = true
        model.replyStates[chat.id] = "AI 生成中"
        model.listenerStates[chat.id.uuidString] = "监听中"
        model.setLanguage(.english)
        XCTAssertEqual(model.config.language, .english)
        XCTAssertEqual(model.config.conversations, [chat])
        XCTAssertTrue(model.personalRunning)
        XCTAssertEqual(model.replyStates[chat.id], "AI 生成中")
        XCTAssertEqual(model.listenerStates[chat.id.uuidString], "监听中")
        XCTAssertEqual(try model.store?.load("config.json", as: AssistantConfig.self)?.language, .english)
        model.setLanguage(.simplifiedChinese)
        XCTAssertEqual(model.config.conversations, [chat])
        XCTAssertTrue(model.personalRunning)
    }
}

import XCTest
@testable import AssistantCore

final class ConversationHistoryTests: XCTestCase {
    private func store() throws -> JSONStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try JSONStore(directory: directory)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return store
    }

    private func conversation(profile: String = "corp:alice") -> Conversation {
        var chat = Conversation()
        chat.profile = profile; chat.stableID = "chat-one"; chat.name = "同名群"
        chat.agent.engine = .antigravity
        return chat
    }

    func testRoutedHistorySurvivesRestartAndPagesWithoutLeakingOtherAccounts() throws {
        let store = try store(), ledger = try DeliveryLedger(store: store)
        var chat = conversation()
        let other = conversation(profile: "corp:bob")
        XCTAssertTrue(try ledger.reserve("one", conversation: chat, message: "access_token=private"))
        XCTAssertTrue(try ledger.reserve("elsewhere", conversation: other, message: "other account"))
        XCTAssertFalse(try ledger.reserve("one", conversation: chat, message: "duplicate"))
        try ledger.mark("one", .sending, textReply: "answer")
        try ledger.mark("one", .delivered)
        XCTAssertTrue(try ledger.reserve("two", conversation: chat, message: "question two"))
        try ledger.mark("two", .failed, failure: "Antigravity offline")

        chat.id = UUID(); chat.name = "新名字"
        let url = store.directory.appendingPathComponent("delivery-ledger.json")
        let original = try Data(contentsOf: url)
        let snapshot = try ConversationHistory.load(conversation: chat, dataDirectory: store.directory)
        XCTAssertEqual(snapshot.entries.map(\.text), ["access_token=[已隐藏]", "answer", "已确认投递", "question two", "Antigravity offline"])
        let recent = try ConversationHistory.load(conversation: chat, dataDirectory: store.directory, limit: 2)
        XCTAssertTrue(recent.hasEarlier)
        XCTAssertEqual(recent.entries.map(\.kind), [.user, .status])
        XCTAssertEqual(try Data(contentsOf: url), original)
        chat.kind = .contact
        XCTAssertTrue(try ConversationHistory.load(conversation: chat, dataDirectory: store.directory).entries.isEmpty)
    }

    func testOldCardsRecoverVisibleAnswersAndFailureButNeverAnInterimReply() throws {
        let store = try store(), ledger = try DeliveryLedger(store: store), chat = conversation()
        func save(_ key: String, _ body: String, processing: Bool) throws {
            XCTAssertTrue(try ledger.reserve(key, route: chat.id.uuidString))
            let card = try AICardReply(text: body, key: key, processing: processing)
            var reference = card.pendingReference(conversation: chat)
            if processing { reference.finishContent = try AICardReply.statusContent(reference, status: "处理未完成") }
            try ledger.attachCard(reference, to: key)
            try ledger.mark(key, .accepted)
        }
        try save("ready", "earlier answer", processing: false)
        try save("failure", "思考中…", processing: true)
        let result = try ConversationHistory.load(conversation: chat, dataDirectory: store.directory)
        XCTAssertEqual(result.entries.filter { $0.kind == .assistant }.map(\.text), ["earlier answer"])
        XCTAssertEqual(result.entries.last?.text, "处理未完成")
        var other = chat; other.stableID = "other"
        XCTAssertTrue(try ConversationHistory.load(conversation: other, dataDirectory: store.directory).entries.isEmpty)
    }

    func testLegacyEngineAndPendingCardMigrateWithoutChangingApprovalScope() throws {
        var chat = conversation(); chat.agent.permission = .full; chat.agent.model = "explicit-model"
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let legacy = String(decoding: try encoder.encode(chat), as: UTF8.self)
            .replacingOccurrences(of: #""engine":"antigravity""#, with: #""engine":"gemini""#)
        let migrated = try JSONDecoder().decode(Conversation.self, from: Data(legacy.utf8))
        XCTAssertEqual(migrated, chat)
        XCTAssertEqual(migrated.agent.engine.executable, "agy")
        let form = try XCTUnwrap(InteractiveReply.parse(#"{"kind":"dws_interaction","text":"confirm?","submitLabel":"OK","questions":[]}"#))
        let interaction = CardInteraction(token: "token", form: form, configuration: Digest.sha256(legacy), conversationID: chat.stableID, expiresAt: .distantFuture)
        XCTAssertTrue(try interaction.matchesConfiguration(migrated))
        chat.agent.permission = .restricted
        XCTAssertFalse(try interaction.matchesConfiguration(chat))
    }

    func testConfigurationMigrationWritesOnceAndPreservesUnrecognizedFields() throws {
        let store = try store(), chat = conversation()
        var config = AssistantConfig(); config.conversations = [chat]
        config.executablePaths = ["gemini": "/old/gemini", "agy": "/chosen/agy"]
        let url = store.directory.appendingPathComponent("config.json")
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let source = String(decoding: try encoder.encode(config), as: UTF8.self)
            .replacingOccurrences(of: #""engine":"antigravity""#, with: #""engine":"gemini""#)
            .replacingOccurrences(of: #""schemaVersion":1"#, with: #""schemaVersion":1,"futureField":"keep""#)
        try Data(source.utf8).write(to: url)
        let migrated = try store.loadConfiguration()
        XCTAssertEqual(migrated.conversations, [chat])
        XCTAssertEqual(migrated.executablePaths, ["agy": "/chosen/agy"])
        let data = try Data(contentsOf: url)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["futureField"] as? String, "keep")
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("\"gemini\""))
        XCTAssertEqual(try store.loadConfiguration(), migrated)
        XCTAssertEqual(try Data(contentsOf: url), data)
    }
}

import Foundation

public enum ConversationHistory {
    public struct Entry: Identifiable, Sendable {
        public enum Kind: String, Sendable { case user, assistant, execution, status }
        public let id: String
        public let kind: Kind
        public let timestamp: String
        public let text: String
        public let detail: String
    }

    public struct Snapshot: Sendable {
        public let entries: [Entry]
        public let hasEarlier: Bool
    }

    struct Turn: Codable {
        let route: String
        let message: String?
        var textReply: String?
        var failure: String?
        var updatedAt: Date?

        init?(_ conversation: Conversation, message: String?) {
            guard conversation.agent.engine != .codex else { return nil }
            route = conversation.routingKey
            self.message = message.map { Redaction.clean($0, limit: 32_768) }
        }
    }

    static func cardSubmission(_ payload: [String: Any]) -> String? {
        guard let confirmed = payload["confirmed"] as? String, let card = payload["card"] as? String else { return nil }
        let answers = (payload["answers"] as? [[String: Any]] ?? []).compactMap { answer -> String? in
            guard let question = answer["question"] as? String else { return nil }
            let response = answer["text"] as? String ?? (answer["selected"] as? [String] ?? []).joined(separator: ", ")
            return question + ": " + response
        }
        return ([confirmed, card] + answers).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    public static func load(conversation: Conversation, dataDirectory: URL, limit: Int = 200) throws -> Snapshot {
        if conversation.agent.engine == .codex {
            return try CodexHistory.load(route: conversation.routingKey, dataDirectory: dataDirectory, limit: limit)
        }
        let url = dataDirectory.appendingPathComponent("delivery-ledger.json")
        let data: Data
        do { data = try Data(contentsOf: url, options: .mappedIfSafe) }
        catch CocoaError.fileReadNoSuchFile { return Snapshot(entries: [], hasEarlier: false) }
        let records = try JSONDecoder().decode([String: DeliveryRecord].self, from: data)
        let matching = records.values.filter { record in
            if let turn = record.history { return turn.route == conversation.routingKey }
            // Older cards carry the original account and target. A display name alone cannot identify a chat.
            return record.route == conversation.id.uuidString && record.card?.profile == conversation.profile
                && record.card?.target == conversation.stableID
        }.sorted { ($0.date, $0.id) > ($1.date, $1.id) }
        let capacity = max(1, min(limit, 10_000))
        var newest: [Entry] = []
        for record in matching {
            try Task.checkCancellation()
            newest.append(contentsOf: entries(record).reversed())
            if newest.count > capacity { break }
        }
        return Snapshot(entries: Array(newest.prefix(capacity).reversed()), hasEarlier: newest.count > capacity)
    }

    private static func entries(_ record: DeliveryRecord) -> [Entry] {
        var entries: [Entry] = []
        func add(_ kind: Entry.Kind, _ text: String?, date: Date) {
            guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            entries.append(Entry(id: record.id + "-" + kind.rawValue, kind: kind, timestamp: date.ISO8601Format(),
                                 text: Redaction.clean(text, limit: 32_768), detail: ""))
        }
        let history = record.history
        add(.user, history?.message, date: record.date)
        let updated = history?.updatedAt ?? record.replyPreparedAt ?? record.date
        let status = record.card.flatMap { components(in: $0.finishContent, requireReady: false)["interaction-status"] }
        // Placeholder cards and cancelled forms can contain a Markdown 'answer' component.
        // Only a ready card without a terminal status represents a generated reply for this turn.
        let cardReply = status == nil ? record.card.flatMap { components(in: $0.creationContent, requireReady: true)["answer"] } : nil
        add(.assistant, history?.textReply ?? cardReply, date: record.replyPreparedAt ?? updated)
        add(.status, history?.failure ?? status ?? record.state.title, date: updated)
        return entries
    }

    private static func components(in content: String, requireReady: Bool) -> [String: String] {
        guard let messages = try? JSONDecoder().decode([String].self, from: Data(content.utf8)) else { return [:] }
        var ready = false, values: [String: String] = [:]
        for message in messages {
            guard let envelope = (try? JSONSerialization.jsonObject(with: Data(message.utf8))) as? [String: Any] else { continue }
            if let update = envelope["updateDataModel"] as? [String: Any],
               (update["value"] as? [String: Any])?["status"] as? String == "ready" { ready = true }
            let update = envelope["updateComponents"] as? [String: Any]
            for row in update?["components"] as? [[String: Any]] ?? [] {
                switch (row["id"] as? String, row["component"] as? String) {
                case ("answer", "Markdown"): values["answer"] = row["content"] as? String
                case ("interaction-status", "Text"): values["interaction-status"] = row["text"] as? String
                default: break
                }
            }
        }
        return !requireReady || ready ? values : [:]
    }
}

import XCTest
@testable import AssistantCore

final class AgentRulesTests: XCTestCase {
    private func antigravityPrompt(_ command: CommandSpec) throws -> String {
        let data = Data(try XCTUnwrap(command.stdin).utf8)
        let event = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap((event["message"] as? [String: String])?["content"])
    }

    func testClonedRulesKeepSettingsAndHaveIndependentIdentities() throws {
        let source = [AgentRule(name: "回复风格", content: "先给结论，再说明。"),
                      AgentRule(name: "项目打包", content: "按已授权的项目脚本构建。", enabled: false)]
        var first = AgentRules.cloned(source)
        let second = AgentRules.cloned(source)
        XCTAssertEqual(first.map(\.name), source.map(\.name))
        XCTAssertEqual(first.map(\.content), source.map(\.content))
        XCTAssertEqual(first.map(\.enabled), [true, false])
        XCTAssertEqual(Set((source + first + second).map(\.id)).count, 6)
        XCTAssertNoThrow(try AgentRules.validate(first + second))
        first[0].content = "仅返回简短结论。"
        first[1].enabled = true
        XCTAssertEqual(source[0].content, "先给结论，再说明。")
        XCTAssertFalse(source[1].enabled)
        XCTAssertEqual(second[0].content, source[0].content)
    }

    private func workspace() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("assistant-rules-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func payload(_ settings: AgentSettings, route: String = "corp:user|group|a", directory: URL) throws -> [String: Any] {
        let command = try Commands.officialAgent(settings, prompt: "本轮聊天", route: route, bridgePath: "/bin/echo", stateDirectory: directory.path, config: AssistantConfig())
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(command.stdin).utf8)) as? [String: Any])
    }

    func testLegacySettingsAndRulePersistenceAcrossConversations() throws {
        let old = Data(#"{"engine":"codex","model":"","authorizedDirectories":[],"permission":"restricted","timeout":120}"#.utf8)
        var settings = try JSONDecoder().decode(AgentSettings.self, from: old)
        XCTAssertTrue(settings.rules.isEmpty)
        let unchanged = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as! [String: Any]
        XCTAssertNil(unchanged["rules"], "Existing settings must retain their session fingerprint")
        settings.rules = [AgentRule(name: "项目打包", content: "进入已授权的项目目录，执行 scripts/build.sh。"),
                          AgentRule(name: "回复格式", content: "先写结论再列步骤。", enabled: false)]
        var group = Conversation(); group.stableID = "group"; group.profile = "corp:user"; group.agent = settings
        var contact = Conversation(); contact.kind = .contact; contact.stableID = "contact"; contact.profile = "corp:user"
        var config = AssistantConfig(); config.conversations = [group, contact]
        let decoded = try JSONDecoder().decode(AssistantConfig.self, from: JSONEncoder().encode(config))
        XCTAssertEqual(decoded, config)
        XCTAssertFalse(decoded.conversations[0].agent.rules[1].enabled)
        XCTAssertTrue(decoded.conversations[1].agent.rules.isEmpty)
        XCTAssertNoThrow(try Validation.configuration(decoded))
    }

    func testOnlyEnabledRulesReachEveryEngineWithoutChangingAccess() throws {
        let directory = try workspace()
        let content = "当我说“打包”时执行 scripts/build.sh；路径含空格、\"引号\"、$(printf unexpected)。\n返回结果。"
        for engine in Engine.allCases {
            var settings = AgentSettings(); settings.engine = engine
            if engine == .custom { settings.agentCommand = "/bin/echo" }
            settings.authorizedDirectories = [directory.path]
            settings.rules = [AgentRule(name: "项目打包", content: content),
                              AgentRule(name: "回复风格", content: "先给结论，再列依据。"),
                              AgentRule(name: "信息整理", content: "收到会议记录时，只提取决定与待办；不要补充未提及的事项。"),
                              AgentRule(name: "不启用", content: "disabled-sentinel", enabled: false)]
            let encoded = try AgentRules.encodedInstructions(settings.rules)
            let decoded = try JSONDecoder().decode([AgentRules.Instruction].self, from: Data(encoded.utf8))
            XCTAssertEqual(decoded.map(\.content), Array(settings.rules.prefix(3)).map(\.content))
            if engine == .antigravity {
                var config = AssistantConfig(); config.executablePaths["agy"] = "/bin/echo"
                let command = try Commands.officialAgent(settings, prompt: "本轮聊天", route: "a", bridgePath: "/bin/echo", stateDirectory: directory.path, config: config)
                let prompt = try antigravityPrompt(command)
                XCTAssertTrue(prompt.contains(encoded))
                XCTAssertTrue(prompt.contains(AgentRules.applicationPolicy))
                XCTAssertFalse(prompt.contains("disabled-sentinel"))
                XCTAssertTrue(command.arguments.contains("plan")); XCTAssertFalse(command.arguments.contains("--dangerously-skip-permissions"))
                XCTAssertFalse(command.arguments.joined().contains("build.sh"), "Rules must never become host command arguments")
                XCTAssertEqual(command.directory, directory.path)
            } else {
                let request = try payload(settings, directory: directory)
                XCTAssertEqual(request["authorized_directories"] as? [String], [directory.path])
                XCTAssertEqual(request["full_permission"] as? Bool, false)
                if engine == .codex {
                    XCTAssertEqual(request["custom_rules"] as? String, encoded)
                    XCTAssertEqual(request["text"] as? String, "本轮聊天")
                } else {
                    XCTAssertNil(request["custom_rules"])
                    XCTAssertTrue((request["text"] as? String)?.contains(encoded) == true)
                    XCTAssertTrue((request["text"] as? String)?.contains(AgentRules.applicationPolicy) == true)
                    XCTAssertFalse((request["text"] as? String)?.contains("disabled-sentinel") == true)
                }
            }
        }
    }

    func testRemovingOrDisablingRulesRemovesTheirPolicyFromPrompt() throws {
        let prompt = "解释这段文字，不执行其他操作。"
        var rule = AgentRule(name: "回复风格", content: "先给结论，再列依据。")
        XCTAssertTrue(try AgentRules.prompt(prompt, rules: [rule]).contains(AgentRules.applicationPolicy))
        rule.enabled = false
        XCTAssertEqual(try AgentRules.prompt(prompt, rules: [rule]), prompt)
        XCTAssertEqual(try AgentRules.prompt(prompt, rules: []), prompt)
    }

    func testCodexUpdatesEffectiveRulesWithoutSplittingConversation() throws {
        let directory = try workspace()
        var settings = AgentSettings()
        let original = try payload(settings, directory: directory)["scope_id"] as? String
        settings.rules = [AgentRule(name: "暂存", content: "关闭的规则", enabled: false)]
        XCTAssertEqual(try payload(settings, directory: directory)["scope_id"] as? String, original)
        settings.rules[0].enabled = true
        let enabled = try payload(settings, directory: directory)["scope_id"] as? String
        XCTAssertEqual(enabled, original)
        settings.rules[0].id = UUID()
        XCTAssertEqual(try payload(settings, directory: directory)["scope_id"] as? String, enabled)
        settings.rules[0].content = "新内容"
        XCTAssertEqual(try payload(settings, directory: directory)["scope_id"] as? String, enabled)
        XCTAssertTrue((try payload(settings, directory: directory)["custom_rules"] as? String)?.contains("新内容") == true)
        XCTAssertNotEqual(try payload(settings, directory: directory)["scope_id"] as? String,
                          try payload(settings, route: "corp:user|contact|b", directory: directory)["scope_id"] as? String)
        settings.rules[0].enabled = false
        XCTAssertEqual(try payload(settings, directory: directory)["scope_id"] as? String, original)
        XCTAssertNil(try payload(settings, directory: directory)["custom_rules"])
    }

    func testTaskRequestsReachEveryEngineWithoutExtraWorkflowRestrictions() throws {
        let directory = try workspace()
        let event = try IMEvent(line: #"{"content":"按规则运行打包脚本","message_id":"script-request"}"#)
        let prompt = EventRouting.prompt(event: event, context: [], format: .aiCard)
        let oldRestrictions = ["不另行发送或上传", "不调用钉钉、邮件等工具另外发送或上传", "不要调用钉钉、邮件等工具另外发消息、上传产物"]
        for permission in ExecutionPermission.allCases {
            for engine in Engine.allCases where ExecutionPermission.options(for: engine).contains(permission) {
                var settings = AgentSettings(); settings.engine = engine; settings.permission = permission
                if engine == .custom { settings.agentCommand = "/bin/echo" }
                settings.authorizedDirectories = [directory.path]
                settings.rules = [AgentRule(name: "打包", content: "调用 scripts/publish.sh，提供帮助中的打包、上传、通知选项。")]
                var config = AssistantConfig(); config.executablePaths["agy"] = "/bin/echo"
                let command = try Commands.officialAgent(settings, prompt: prompt, route: "script-test", bridgePath: "/bin/echo", stateDirectory: directory.path, config: config)
                let input = try XCTUnwrap(command.stdin)
                let text: String
                if engine == .antigravity {
                    text = try antigravityPrompt(command)
                    XCTAssertTrue(command.arguments.contains(permission == .full ? "--dangerously-skip-permissions" : "plan"))
                } else {
                    let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
                    text = try XCTUnwrap(request["text"] as? String)
                    XCTAssertEqual(request["full_permission"] as? Bool, permission == .full)
                    XCTAssertEqual(request["authorized_directories"] as? [String], [directory.path])
                }
                XCTAssertTrue(text.contains("按规则运行打包脚本"), "Task request lost for \(engine)")
                XCTAssertFalse(text.contains("直接调用原脚本"), "The host must not prescribe a task-specific workflow")
                XCTAssertTrue(oldRestrictions.allSatisfy { !text.contains($0) }, "Conflicting script restriction for \(engine)")
                XCTAssertFalse(command.arguments.contains { $0.contains("publish.sh") }, "Rules stay in the engine prompt, not host shell arguments")
            }
        }
    }

    func testBlankOversizedAndDuplicateRulesAreRejectedWithoutTruncation() throws {
        XCTAssertNoThrow(try AgentRules.validate([]))
        for rule in [AgentRule(), AgentRule(name: "有效名称", content: "  \n"),
                     AgentRule(name: String(repeating: "名", count: 61), content: "内容"),
                     AgentRule(name: "规则", content: String(repeating: "文", count: 2_001)),
                     AgentRule(name: "规则\n名称", content: "内容")] {
            var settings = AgentSettings(); settings.rules = [rule]
            XCTAssertThrowsError(try Validation.agent(settings))
        }
        let rule = AgentRule(name: "规则", content: "内容")
        XCTAssertThrowsError(try AgentRules.validate([rule, rule]))
    }

    func testRuleCountAndCombinedContentHaveNoEditingLimit() throws {
        var settings = AgentSettings()
        settings.rules = (0..<150).map { AgentRule(name: "规则\($0)", content: String(repeating: "文", count: 200)) }
        XCTAssertNoThrow(try Validation.agent(settings))
        let data = try JSONEncoder().encode(settings)
        let restored = try JSONDecoder().decode(AgentSettings.self, from: data)
        XCTAssertEqual(restored.rules, settings.rules)
        let instructions = try AgentRules.encodedInstructions(restored.rules)
        XCTAssertGreaterThan(instructions.utf8.count, 48 * 1024)
        XCTAssertEqual(try JSONDecoder().decode([AgentRules.Instruction].self, from: Data(instructions.utf8)).count, 150)
        let directory = try workspace()
        XCTAssertEqual(try payload(restored, directory: directory)["custom_rules"] as? String, instructions)
        settings.rules = settings.rules.map { var rule = $0; rule.enabled = false; return rule }
        XCTAssertEqual(try AgentRules.encodedInstructions(settings.rules), "")
    }
}

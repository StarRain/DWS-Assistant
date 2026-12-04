import XCTest
@testable import AssistantCore

final class ChannelTests: XCTestCase {
    func testAntigravityReadsOnlyItsTerminalRecordAndRejectsPartialResults() throws {
        var settings = AgentSettings(); settings.engine = .antigravity; settings.workdir = "/private/tmp"
        var config = AssistantConfig(); config.executablePaths["agy"] = "/bin/echo"
        let command = try Commands.antigravityCLI(settings, prompt: "hello", config: config)
        let select = try XCTUnwrap(command.stdoutRecord)
        XCTAssertNil(select(Data(#"{"event":"assistant","message":{"content":"partial"}}"#.utf8)))
        let record = try XCTUnwrap(select(Data(#"{"event":"result","result":{"status":"SUCCESS","response":"final"}}"#.utf8)))
        var result = CommandResult(status: 0, stdout: String(decoding: record, as: UTF8.self), stderr: "")
        XCTAssertEqual(try Commands.finalAnswer(result, engine: .antigravity), "final")
        result.stderr = #"AGY_ERROR: {"status":"DEADLINE_EXCEEDED","reason":"print_timeout"}"#
        XCTAssertThrowsError(try Commands.finalAnswer(result, engine: .antigravity, executionTimeout: 60)) {
            XCTAssertTrue($0 is ReplyTimeout)
        }
        result = CommandResult(status: 0, stdout: #"{"status":"WAITING","response":"partial"}"#, stderr: "")
        XCTAssertThrowsError(try Commands.finalAnswer(result, engine: .antigravity))
    }
    private func payload(_ settings: AgentSettings) throws -> [String: Any] {
        let command = try Commands.officialAgent(settings, prompt: "hello", route: "corp:user|group|chat", bridgePath: "/bin/echo", stateDirectory: "/tmp/channel-tests", config: AssistantConfig())
        XCTAssertTrue(command.arguments.isEmpty, "Only the official bridge interprets the launch command")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(command.stdin).utf8)) as? [String: Any])
    }

    func testChannelsMapToOfficialNamesAndCustomIsNotAnInstalledCLI() {
        XCTAssertEqual(Set(Engine.allCases.map(\.channel)), Set(["codex", "claudecode", "qoder", "qoderwork", "opencode", "workbuddy", "codebuddy", "antigravity", "pi", "custom"]))
        XCTAssertFalse(Engine.installedCLIEngines.contains(.custom))
        XCTAssertEqual(Engine.qoderwork.executable, "qodercli")
        XCTAssertEqual(Engine.workbuddy.executable, "codebuddy")
        XCTAssertEqual(Engine.executableNames.count, Set(Engine.executableNames).count)
    }

    func testCustomCommandPersistsAndReachesOfficialAdapterUnmodified() throws {
        let old = Data(#"{"engine":"claude","model":"","authorizedDirectories":[],"permission":"restricted","timeout":120}"#.utf8)
        var settings = try JSONDecoder().decode(AgentSettings.self, from: old)
        XCTAssertEqual(settings.agentCommand, "")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(settings), as: UTF8.self).contains("agentCommand"))
        settings.engine = .custom; settings.workdir = "/tmp"
        settings.agentCommand = #"python3 /tmp/agent.py --model local --literal '$(echo text)'"#
        XCTAssertEqual(try JSONDecoder().decode(AgentSettings.self, from: JSONEncoder().encode(settings)), settings)
        let request = try payload(settings)
        XCTAssertEqual(request["channel"] as? String, "custom")
        XCTAssertEqual(request["agent_command"] as? String, settings.agentCommand)
        settings.agentCommand += " --other"
        XCTAssertNotEqual(try payload(settings)["scope_id"] as? String, request["scope_id"] as? String)
        settings.engine = .claude
        let withUnusedCommand = try payload(settings)
        settings.agentCommand = ""
        XCTAssertNil(withUnusedCommand["agent_command"])
        XCTAssertEqual(try payload(settings)["scope_id"] as? String, withUnusedCommand["scope_id"] as? String)
    }

    func testCustomRequiresCommandAndUnsupportedDirectorySettingsAreRejected() throws {
        var settings = AgentSettings(); settings.engine = .custom
        for empty in ["", "  \n "] {
            settings.agentCommand = empty
            XCTAssertThrowsError(try Validation.agent(settings))
        }
        settings.agentCommand = "python3 /tmp/agent.py"
        XCTAssertNoThrow(try Validation.agent(settings))
        settings.authorizedDirectories = ["/tmp", "/var"]
        for engine in [Engine.opencode, .pi, .workbuddy, .codebuddy, .custom] {
            settings.engine = engine
            XCTAssertThrowsError(try Validation.agent(settings), "Do not silently ignore extra directories")
            settings.authorizedDirectories = ["/tmp"]
            XCTAssertNoThrow(try Validation.agent(settings))
            settings.authorizedDirectories = ["/tmp", "/var"]
        }
    }

    func testNewChannelsDoNotReadGeminiDefaultsOrInventMetadata() async throws {
        for engine in [Engine.qoderwork, .opencode, .workbuddy, .codebuddy, .pi, .custom] {
            XCTAssertEqual(EngineDefaults.read(engine: engine, workdir: "", environment: ["GEMINI_MODEL": "wrong-model"]), EngineDefaults())
            let metadata = try await EngineMetadataReader.read(engine: engine, workdir: "", config: AssistantConfig(), cacheDirectory: URL(fileURLWithPath: "/tmp/unused-metadata"))
            XCTAssertTrue(metadata.models.isEmpty)
            XCTAssertEqual(metadata.defaultModel, "")
            XCTAssertFalse(metadata.detail.contains("Gemini"))
            var settings = AgentSettings(); settings.engine = engine; settings.workdir = "/tmp"; settings.agentCommand = "/bin/echo"
            XCTAssertEqual(try payload(settings)["channel"] as? String, engine.channel)
        }
    }
}

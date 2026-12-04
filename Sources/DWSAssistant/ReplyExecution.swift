import Foundation
import AssistantCore

@MainActor
enum ReplyExecution {
    static func downloadImage(_ resource: ImageResource, profile: String, config: AssistantConfig,
                              cache: ImageCache, lease: ImageCacheLease, index: Int, maxPixelSize: Int = 2048) async throws -> String {
        let spec = try Commands.downloadImage(resource, profile: profile, directory: lease.directory, index: index, config: config)
        let download = try await command(spec, timeout: ReplyTimeout.imageRead)
        try Task.checkCancellation()
        guard download.status == 0 else { throw AssistantError.command("图片下载失败或超过 8 MB 限制") }
        return try cache.image(from: download, resource: resource, index: index, lease: lease, maxPixelSize: maxPixelSize)
    }

    static func agent(_ spec: CommandSpec, settings: AgentSettings, progress: CardProgressUpdates? = nil, approval: EngineApprovalCallbacks? = nil) async throws -> CommandResult {
        do {
            if let progress { return try await progress.run(spec, approval: approval) }
            return try await EngineApprovalProcess.run(spec, approval: approval?.decide, didRespond: approval?.didRespond)
        } catch AssistantError.timedOut {
            // Antigravity runs directly under the configured timer. Other adapters
            // report their own configured deadline and have a separate host
            // watchdog with a grace period for returning the final response.
            if settings.engine == .antigravity { throw ReplyTimeout.executionLimit(seconds: settings.timeout) }
            throw ReplyTimeout.resultWait(seconds: Int(spec.timeout.rounded()))
        }
    }

    static func command(_ spec: CommandSpec, timeout: (Int) -> ReplyTimeout) async throws -> CommandResult {
        do { return try await ProcessRunner.run(spec) }
        catch AssistantError.timedOut { throw timeout(Int(spec.timeout.rounded())) }
    }
}

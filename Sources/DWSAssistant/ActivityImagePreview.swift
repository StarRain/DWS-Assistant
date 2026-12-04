import SwiftUI
import AssistantCore

struct ActivityImageSource: Codable, Equatable {
    let profile: String
    let conversationID: String
    let messageID: String

    // The marker controls presentation only. Resource IDs come from DWS message metadata.
    private static let marker = try! NSRegularExpression(
        pattern: #"\[(?:图片消息|图片|图像|image|picture)\](?:\s*\(mediaId=[^()\s]{1,511}\))?(?:\s*注意：如需下载使用dws chat message download-media命令下载)?"#,
        options: .caseInsensitive)

    init?(event: IMEvent, profile: String) {
        guard event.isMessage, !event.conversationID.isEmpty, !event.messageID.isEmpty,
              event.imageMessageIDs.contains(event.messageID) else { return nil }
        let text = event.content
        let range = NSRange(text.startIndex..., in: text)
        guard Self.marker.firstMatch(in: text, range: range) != nil || text.contains("![") else { return nil }
        self.profile = profile
        conversationID = event.conversationID
        messageID = event.messageID
    }

    static func isImagePlaceholder(_ content: String) -> Bool {
        let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("[") else { return false }
        let range = NSRange(text.startIndex..., in: text)
        return marker.firstMatch(in: text, range: range)?.range == range
    }
}

enum ActivityImageResult {
    case thumbnails([NSImage])
    case denied, unavailable
}

@MainActor
final class ActivityImageLoader {
    private final class Entry {
        let result: ActivityImageResult
        init(_ result: ActivityImageResult) { self.result = result }
    }

    private let results = NSCache<NSString, Entry>()
    private var queue: Task<Void, Never>?
    private let directory: URL
    private let maxPixels = 384

    init(directory: URL) {
        self.directory = directory
        results.countLimit = 100
        results.totalCostLimit = 16 * 1024 * 1024
    }

    func load(_ source: ActivityImageSource, config: AssistantConfig, retry: Bool,
              isCurrent: @escaping @MainActor () -> Bool) async throws -> ActivityImageResult {
        guard isCurrent() else { throw CancellationError() }
        let key = DeliveryLedger.key(identity: "personal", profile: source.profile, target: source.conversationID, messageID: source.messageID) as NSString
        if retry { results.removeObject(forKey: key) }
        if let entry = results.object(forKey: key) { return entry.result }

        // Only visible rows enqueue work. Read one preview at a time, releasing its
        // download lease before the next row and skipping rows scrolled out of view.
        let previous = queue
        let next = Task { () throws -> ActivityImageResult in
            await previous?.value
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
            if let entry = results.object(forKey: key) { return entry.result }
            let result: ActivityImageResult
            var cost = 1
            do {
                let ids = [source.messageID]
                let spec = try Commands.imageDetails(messageIDs: ids, conversationID: source.conversationID, profile: source.profile, config: config)
                let details = try await ReplyExecution.command(spec, timeout: ReplyTimeout.imageRead)
                let resources = try IncomingImages.resources(details, messageIDs: ids, conversationID: source.conversationID)
                try Task.checkCancellation()
                guard isCurrent() else { throw CancellationError() }
                // Previews reuse one scratch slot and leave the AI's download quota available.
                let cache = try ImageCache(directory: directory, capacity: ImageCache.maximumImageBytes * 2)
                let lease = try cache.reserve(count: 1)
                defer { try? cache.release(lease) }
                var images: [NSImage] = []
                for resource in resources {
                    try Task.checkCancellation()
                    guard isCurrent() else { throw CancellationError() }
                    let path = try await ReplyExecution.downloadImage(resource, profile: source.profile, config: config,
                                                                      cache: cache, lease: lease, index: 0, maxPixelSize: maxPixels)
                    let data = try Data(contentsOf: URL(fileURLWithPath: path))
                    guard let image = NSImage(data: data) else { throw AssistantError.invalid("图片无法解码") }
                    images.append(image)
                }
                result = .thumbnails(images)
                cost = images.count * maxPixels * maxPixels * 4
            } catch IncomingImageError.messageReadDenied {
                result = .denied
            } catch {
                result = .unavailable
            }
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
            results.setObject(Entry(result), forKey: key, cost: cost)
            return result
        }
        queue = Task { _ = await next.result }
        return try await withTaskCancellationHandler {
            try await next.value
        } onCancel: { next.cancel() }
    }
}

struct ActivityImagePreview: AssistantLocalizedView {
    @Environment(\.locale) var locale
    @EnvironmentObject private var model: AssistantModel
    let source: ActivityImageSource
    @State private var result: ActivityImageResult?
    @State private var attempt = 0

    var body: some View {
        Group {
            if model.accountOK && model.profile?.id == source.profile {
                VStack(alignment: .leading, spacing: 0) {
                    switch result {
                    case let .thumbnails(images):
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .top, spacing: 8) { thumbnails(images) }
                            VStack(alignment: .leading, spacing: 8) { thumbnails(images) }
                        }
                    case .denied:
                        Text(l("当前钉钉账号未获准读取图片消息"))
                    case .unavailable:
                        HStack(spacing: 8) {
                            Text(l("图片暂时无法预览"))
                            Button(l("重试")) { attempt += 1 }.buttonStyle(.link)
                        }
                    case nil:
                        ProgressView(l("正在加载图片")).controlSize(.small)
                    }
                }
                .task(id: attempt) {
                    result = nil
                    let loaded = try? await model.activityImages(for: source, retry: attempt > 0)
                    if !Task.isCancelled { result = loaded ?? .unavailable }
                }
            } else {
                Text(l("请切换到接收这条消息的账号查看图片"))
            }
        }
        .font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder private func thumbnails(_ images: [NSImage]) -> some View {
        ForEach(images.indices, id: \.self) { index in
            let image = images[index]
            let scale = min(1, 240 / max(image.size.width, 1), 160 / max(image.size.height, 1))
            Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                .frame(width: image.size.width * scale, height: image.size.height * scale)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .accessibilityLabel(l("收到的图片"))
        }
    }
}

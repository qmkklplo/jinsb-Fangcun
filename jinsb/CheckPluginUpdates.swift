// CheckPluginUpdates.swift — add to the existing jinsb app target.
// Read-only. The only network destinations are the two fixed repo.json URLs.
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

#if canImport(AppIntents) && !TWO_SOURCE_TESTS
import AppIntents

struct FCCheckPluginUpdatesIntent: AppIntent {
    static let title: LocalizedStringResource = "检查插件更新"
    static let description = IntentDescription("检查方寸之间和 Jond_ie 中文源中已安装的插件，返回文本。不会安装或启用插件。")
    static let supportedModes: IntentModes = .background

    @Parameter(title: "仅在有更新或检查异常时返回文本", default: false)
    var changesOnly: Bool

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let summary = try await FCPluginReview.checkDevice()
        return .result(value: summary.text(quiet: changesOnly))
    }
}
#endif

enum FCPluginReview {
    enum Feed: String, CaseIterable, Sendable {
        case fangcun = "https://jinsb-taplock.relaxedlobster128.chatgpt.site"
        case chinese = "https://jinsb-jond-zh.relaxedlobster128.chatgpt.site"

        var title: String { self == .fangcun ? "方寸之间" : "Jond_ie 中文源" }
        // Inputs may identify an origin, but can never supply the request URL.
        var index: URL { URL(string: rawValue + "/repo.json")! }
        static func match(_ value: String) -> Feed? {
            let s = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let parts = URLComponents(string: s), parts.scheme?.lowercased() == "https",
                  let host = parts.host?.lowercased(), parts.user == nil, parts.password == nil,
                  parts.query == nil, parts.fragment == nil,
                  parts.port == nil || parts.port == 443,
                  ["", "/", "/repo.json"].contains(parts.percentEncodedPath) else { return nil }
            guard let feed = Feed(rawValue: "https://" + host) else { return nil }
            // Also reject escaped hosts, empty ports and URL parser normalization.
            let root = feed.rawValue + (parts.port == 443 ? ":443" : "")
            return s.lowercased() == root + parts.percentEncodedPath ? feed : nil
        }
    }

    struct Version: Comparable, Sendable {
        let raw: String
        private let parts: [UInt64]
        init?(_ value: String) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.utf8.count <= 64 else { return nil }
            let body = trimmed.hasPrefix("v") || trimmed.hasPrefix("V") ? String(trimmed.dropFirst()) : trimmed
            let fields = body.split(separator: ".", omittingEmptySubsequences: false)
            var values: [UInt64] = []
            for field in fields {
                guard !field.isEmpty, field.utf8.allSatisfy({ (48...57).contains($0) }),
                      let n = UInt64(field) else { return nil }
                values.append(n)
            }
            while values.last == 0 { values.removeLast() }
            raw = trimmed
            parts = values
        }
        static func == (lhs: Version, rhs: Version) -> Bool { lhs.parts == rhs.parts }
        static func < (lhs: Version, rhs: Version) -> Bool {
            lhs.parts.lexicographicallyPrecedes(rhs.parts)
        }
    }

    private struct Record: Decodable {
        let id: String
        let name: String?
        let version: String
        let app: String?
        let only: String?
        enum CodingKeys: String, CodingKey { case id, name, version, app, only }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            name = try c.decodeIfPresent(String.self, forKey: .name)
            app = try c.decodeIfPresent(String.self, forKey: .app)
            only = try c.decodeIfPresent(String.self, forKey: .only)
            if let v = try? c.decode(String.self, forKey: .version) {
                version = v
            } else {
                version = try c.decode(Decimal.self, forKey: .version).description
            }
        }
    }
    // Drop other origins before interpreting their versions, names or app targets.
    // The host regards a local record as installed only if its script is a string.
    // Check its type without storing it in a record or passing it to the network.
    private struct LocalHeader: Decodable {
        let source: String?
        let hasScript: Bool
        enum CodingKeys: String, CodingKey { case source, script }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            source = try? c.decode(String.self, forKey: .source)
            hasScript = (try? c.decode(String.self, forKey: .script)) != nil
        }
    }
    private struct Item: Sendable {
        let id: String
        let name: String
        let version: Version
        let app: String
        let only: String
        init?(_ record: Record) {
            guard FCPluginReview.identifier(record.id), let ver = Version(record.version) else { return nil }
            let target = record.app ?? ""
            guard target.isEmpty || FCPluginReview.identifier(target) else { return nil }
            id = record.id
            let label = (record.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let clean = label.unicodeScalars.filter {
                !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0)
            }
            let shown = String(String.UnicodeScalarView(clean).prefix(60))
            name = shown.isEmpty ? id : shown
            version = ver
            app = target
            only = record.only ?? ""
        }
    }
    private static func identifier(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 100 && !s.hasPrefix(".") && s.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 46 || $0 == 95
        }
    }

    struct Report: Sendable {
        var checked = 0
        var desktop: [String] = []
        var apps: [String] = []
        var warnings: [String] = []
        func text(quiet: Bool) -> String {
            let n = desktop.count + apps.count
            if quiet && n == 0 && warnings.isEmpty { return "" }
            var lines: [String] = []
            if n > 0 { lines.append("发现 \(n) 个更新，已比对 \(checked) 个插件") }
            else if !warnings.isEmpty { lines.append("检查未完成，已比对 \(checked) 个插件") }
            else if checked == 0 { lines.append("没有来自这两个源的可检查插件") }
            else { lines.append("已检查 \(checked) 个插件，未发现更新") }
            if !desktop.isEmpty { lines += ["", "桌面插件"] + desktop }
            if !apps.isEmpty { lines += ["", "应用内插件"] + apps }
            if !warnings.isEmpty { lines += ["", "需确认"] + warnings }
            return lines.joined(separator: "\n")
        }
    }

    // Optional decoding per entry avoids losing the entire feed to one bad row.
    private struct Row: Decodable {
        let value: Record?
        let id: String?
        init(from decoder: Decoder) throws {
            value = try? Record(from: decoder)
            let c = try? decoder.container(keyedBy: Record.CodingKeys.self)
            id = try? c?.decode(String.self, forKey: .id)
        }
    }
    private struct Catalog: Decodable { let packages: [Row] }
    private static let maxBytes = 8 * 1024 * 1024

    // Do not call sources_installed(): that function can install bundled defaults.
    static func checkDevice() async throws -> Report {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return Report(warnings: ["无法定位本机插件记录"])
        }
        let folder = base.appendingPathComponent("sources", isDirectory: true)
            .appendingPathComponent("installed", isDirectory: true)
        let saved = UserDefaults.standard.stringArray(forKey: "sources") ?? []
        return try await check(folder: folder, subscriptions: saved) { try await download($0) }
    }

    typealias Fetch = @Sendable (Feed) async throws -> Data
    static func check(folder: URL, subscriptions: [String], fetch: @escaping Fetch) async throws -> Report {
        var report = Report()
        let active = Set(subscriptions.compactMap(Feed.match))
        if active.isEmpty { return Report(warnings: ["没有订阅方寸之间或 Jond_ie 中文源"]) }
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys),
                                                                  options: .skipsHiddenFiles)
        } catch {
            return Report(warnings: ["无法读取已安装记录，请检查是否在原 jinsb 的数据容器内运行"])
        }
        var grouped: [Feed: [Item]] = [:]
        var badLocal = 0
        for file in files where file.pathExtension == "json" {
            try Task.checkCancellation()
            guard let attrs = try? file.resourceValues(forKeys: keys), attrs.isRegularFile == true,
                  attrs.isSymbolicLink != true, let size = attrs.fileSize, size <= maxBytes,
                  let raw = try? Data(contentsOf: file), raw.count <= maxBytes,
                  let header = try? JSONDecoder().decode(LocalHeader.self, from: raw) else { badLocal += 1; continue }
            guard let origin = header.source, let feed = Feed.match(origin), active.contains(feed) else { continue }
            guard header.hasScript, let r = try? JSONDecoder().decode(Record.self, from: raw),
                  let item = Item(r), file.lastPathComponent == item.id + ".json" else { badLocal += 1; continue }
            grouped[feed, default: []].append(item)
        }
        if badLocal > 0 { report.warnings.append("\(badLocal) 条本机记录异常，已跳过") }
        let requested = Feed.allCases.filter { grouped[$0] != nil }
        let indices = await withTaskGroup(of: (Feed, Data?).self) { group in
            for feed in requested {
                group.addTask { (feed, try? await fetch(feed)) }
            }
            var result: [Feed: Data] = [:]
            for await (feed, data) in group { result[feed] = data }
            return result
        }
        try Task.checkCancellation()
        for feed in requested {
            guard let raw = indices[feed], raw.count <= maxBytes,
                  let catalog = try? JSONDecoder().decode(Catalog.self, from: raw),
                  !catalog.packages.isEmpty, catalog.packages.count <= 10000 else {
                report.warnings.append("\(feed.title) 暂时无法读取或索引无效")
                continue
            }
            let rows = Dictionary(grouping: catalog.packages, by: { $0.id ?? "" })
            for local in (grouped[feed] ?? []).sorted(by: { $0.id < $1.id }) {
                let label = "\(feed.title) · \(local.name)"
                guard let matches = rows[local.id] else {
                    report.warnings.append("\(label) 在该源中未找到"); continue
                }
                guard matches.count == 1, let rec = matches[0].value, let remote = Item(rec),
                      remote.app == local.app, remote.only == local.only else {
                    report.warnings.append("\(label) 条目重复、版本异常或适用范围有变，已跳过"); continue
                }
                report.checked += 1
                guard remote.version > local.version else { continue }
                let line = "\(local.name)  \(local.version.raw) → \(remote.version.raw)（\(feed.title)）"
                if local.app.isEmpty { report.desktop.append(line) }
                else {
                    let target = local.app == "com.openai.chat" ? "ChatGPT" : local.app
                    report.apps.append("\(target) · \(line)")
                }
            }
        }
        return report
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
    static func download(_ feed: Feed) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 7
        config.timeoutIntervalForResource = 10
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: feed.index)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        #if canImport(FoundationNetworking)
        let (data, response) = try await session.data(for: request)
        #else
        let (bytes, response) = try await session.bytes(for: request)
        #endif
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == feed.index,
              http.expectedContentLength <= Int64(maxBytes) else { throw URLError(.badServerResponse) }
        #if !canImport(FoundationNetworking)
        var data = Data()
        for try await byte in bytes {
            guard data.count < maxBytes else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        #endif
        guard data.count <= maxBytes else { throw URLError(.dataLengthExceedsMaximum) }
        return data
    }
}


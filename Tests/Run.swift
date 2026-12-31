import Foundation

private actor Requests {
    var feeds: [String] = []
    func hit(_ source: FCPluginReview.Feed) { feeds.append(source.rawValue) }
}

@main
enum RunChecks {
    typealias Review = FCPluginReview
    typealias Feed = Review.Feed
    typealias Version = Review.Version
    // Use only the two compiled-in public JSON indices. Feed changes should
    // not invalidate the fixed historical fixtures used by offline checks.
    static func probe(_ key: String) async throws {
        let feed: Feed
        switch key {
        case "fc": feed = .fangcun
        case "zh": feed = .chinese
        default: throw URLError(.badURL)
        }

        struct Listing: Decodable {
            let packages: [Entry]
            struct Entry: Decodable {
                let id: String
                let version: String
                enum CodingKeys: String, CodingKey { case id, version }
                init(from decoder: Decoder) throws {
                    let fields = try decoder.container(keyedBy: CodingKeys.self)
                    id = try fields.decode(String.self, forKey: .id)
                    if let text = try? fields.decode(String.self, forKey: .version) {
                        version = text
                    } else {
                        version = try fields.decode(Decimal.self, forKey: .version).description
                    }
                }
            }
        }

        var bytes: Data?
        for attempt in 1...3 {
            do {
                bytes = try await Review.download(feed)
                break
            } catch {
                if attempt == 3 {
                    print("::error::\(feed.title) 三次请求均失败，请检查网络和索引地址")
                    throw error
                }
                try await Task.sleep(nanoseconds: UInt64(attempt) * 1_000_000_000)
            }
        }
        guard let bytes,
              let catalog = try? JSONDecoder().decode(Listing.self, from: bytes),
              (1...10000).contains(catalog.packages.count) else {
            print("::error::\(feed.title) 无法解析索引，或条目数量异常")
            throw URLError(.cannotParseResponse)
        }
        var ids = Set<String>()
        for record in catalog.packages {
            let id = record.id
            guard !id.isEmpty, id.utf8.count <= 100, !id.hasPrefix("."),
                  id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                      || (97...122).contains($0) || [45,46,95].contains($0) }),
                  ids.insert(id).inserted, Version(record.version) != nil else {
                print("::error::\(feed.title) 存在重复条目、无效 ID 或无法比较的版本")
                throw URLError(.cannotParseResponse)
            }
        }
        print("通过 · \(feed.title) · \(ids.count) 条有效记录")
    }

    static func main() async throws {
        if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--feed" {
            try await probe(CommandLine.arguments[2])
            return
        }
        var passed = 0
        func expect(_ value: Bool, _ message: String, line: Int = #line) {
            if !value { fatalError("Line \(line) • \(message)") }
            passed += 1
        }
        let fc = Feed.fangcun.rawValue, zh = Feed.chinese.rawValue
        for f in Feed.allCases {
            for suffix in ["", "/", "/repo.json", ":443/repo.json"] {
                expect(Feed.match(f.rawValue + suffix) == f, "valid source")
            }
            for suffix in [".fake", "/x", "/../repo.json", ":1", "/REPO.json", "/repo.json?test", "#abc", "/repo.json/", "@example.org"] {
                expect(Feed.match(f.rawValue + suffix) == nil, "bad source \(suffix)")
            }
        }
        for other in ["http://jinsb-taplock.relaxedlobster128.chatgpt.site", "jinsb://default", "https://jond-ie.github.io/jinsb-repo/", "https://bad@jinsb-jond-zh.relaxedlobster128.chatgpt.site"] {
            expect(Feed.match(other) == nil, "third party excluded")
        }
        expect(Version("1.0.10")! > Version("1.0.9")!, "numeric ordering")
        expect(Version("v1.2") == Version("1.2.0"), "trailing zero")
        expect(Version("0.0.1")! > Version("0")!, "zero")
        for bad in ["", "v", "1.", "1..2", "1.2-beta", "1e3", "-4", "0.1+new", String(repeating:"7", count:40)] {
            expect(Version(bad) == nil, "invalid version")
        }
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        func write(_ id: String, _ version: String, _ source: String?, app: String? = nil, only: String? = nil,
                   as filename: String? = nil, name: String? = nil) throws {
            var fields = ["id":id, "version":version, "name":name ?? id, "script":""]
            fields["source"] = source; fields["app"] = app; fields["only"] = only
            try JSONSerialization.data(withJSONObject: fields).write(to: folder.appendingPathComponent((filename ?? id)+".json"))
        }
        func fixture(_ name: String) throws -> Data {
            try Data(contentsOf: URL(fileURLWithPath:"Tests/Fixtures/"+name+".json"))
        }
        let fData = try fixture("fc"), zData = try fixture("zh")
        let fixtureFetch: Review.Fetch = { feed in feed == .fangcun ? fData : zData }
        let never: Review.Fetch = { _ in fatalError("network should be unused") }
        var report = try await Review.check(folder: folder, subscriptions: [fc], fetch: never)
        expect(!report.text(quiet:true).isEmpty && !fm.fileExists(atPath:folder.path), "read does not create directories")
        try fm.createDirectory(at:folder,withIntermediateDirectories:false)
        try write("ui.taplock.home","0.0.0","https://different.invalid")
        try write("unknown","0.0.1",nil)
        report = try await Review.check(folder: folder, subscriptions:[fc,zh],fetch:never)
        expect(report.checked == 0 && report.text(quiet:true) == "", "unrelated sources ignored")
        try write("ui.chatgpt.lightpaste","0.0.9",fc+"/repo.json",app:"com.openai.chat",name:"轻贴")
        try write("ui.quietpaste.banner","0.1.0",fc+"/",name:"轻隐")
        try write("com.johndie.pulloverpro","1.0.9",zh,only:"bar",name:"PullOver Pro")
        try write("com.johndie.triggrlite","1.0.6",zh)
        try write("ui.nethud.align","0.2",fc)
        try write("com.johndie.bounceit","1.0.1","https://jond-ie.github.io/jinsb-repo/")
        let otherFile = folder.appendingPathComponent("other.json")
        try Data(#"{"source":"https://different.invalid","version":{"unexpected":1}}"#.utf8).write(to:otherFile)
        let requests = Requests()
        let before = try inventory(folder)
        report = try await Review.check(folder:folder,subscriptions:[fc,zh,fc+"/repo.json","https://different.invalid"]) { f in
            await requests.hit(f)
            return try await fixtureFetch(f)
        }
        let urls = await requests.feeds
        expect(urls.sorted() == [fc,zh].sorted(),"only requested each source once")
        expect(report.checked == 5 && report.warnings.isEmpty, "installed allowlisted records only")
        expect(report.desktop.count == 2 && report.apps.count == 1, "classify independently")
        expect(report.apps.first?.contains("ChatGPT") == true, "name the app")
        expect(report.text(quiet:true).contains("1.0.9 → 1.0.23"), "numeric and source match")
        expect(!report.text(quiet:true).contains("align"), "no downgrade")
        expect(!report.text(quiet:true).contains("triggr"), "no reinstall")
        expect(!report.text(quiet:true).contains("bounceit"), "other source with same ID")
        let after = try inventory(folder)
        expect(before == after, "installed files never changed")
        print("模拟记录 + 两源样例")
        print(report.text(quiet:false))
        let none = try await Review.check(folder:folder,subscriptions:[],fetch:never)
        expect(!none.warnings.isEmpty, "no subscriptions")
        let one = try await Review.check(folder:folder,subscriptions:[zh]) { f in
            precondition(f == .chinese)
            return zData
        }
        expect(one.checked == 2 && one.desktop.count == 1 && one.apps.isEmpty, "unsubscribed sources ignored")
        let partial = try await Review.check(folder:folder,subscriptions:[fc,zh]) { f in
            if f == .chinese { throw URLError(.timedOut) }
            return fData
        }
        expect(partial.checked == 3 && partial.warnings.count == 1 && partial.apps.count == 1, "independent feeds")
        expect(partial.text(quiet:true).contains("暂时无法读取"),"partial failure surfaced")
        for bad in [Data("<html>offline</html>".utf8),Data(#"{"packages":[]}"#.utf8),Data(count:8*1024*1024+1)] {
            let fail = try await Review.check(folder:folder,subscriptions:[fc]) { _ in bad }
            expect(!fail.text(quiet:true).isEmpty && !fail.text(quiet:false).contains("未发现更新"), "bad response")
        }
        let duplicate = Data(#"{"packages":[{"id":"ui.chatgpt.lightpaste","app":"com.openai.chat","version":"1.0"},{"id":"ui.chatgpt.lightpaste","app":"com.openai.chat","version":"5.0"},{"id":"ui.quietpaste.banner","version":"1.0","app":"com.example.other"},{"id":"ui.nethud.align","version":"9.0"}]}"#.utf8)
        let ambiguous = try await Review.check(folder:folder,subscriptions:[fc]) { _ in duplicate }
        expect(ambiguous.checked == 1 && ambiguous.warnings.count == 2 && ambiguous.desktop.count == 1, "duplicates and changed target guarded")
        let swapped = try await Review.check(folder:folder,subscriptions:[fc]) { _ in zData }
        expect(swapped.checked == 0 && swapped.warnings.count == 3, "unlisted IDs never cross feeds")
        try write("ui.chatgpt.lightpaste","0.1",fc,app:"com.openai.chat")
        try write("ui.quietpaste.banner","0.1.1",fc)
        try write("com.johndie.pulloverpro","1.0.23",zh,only:"bar")
        let latest = try await Review.check(folder:folder,subscriptions:[fc,zh],fetch:fixtureFetch)
        expect(latest.checked == 5 && latest.text(quiet:true).isEmpty && latest.text(quiet:false).contains("未发现更新"), "quiet result")
        try write("bad.name","0.2",fc,as:"different")
        try Data("bad json".utf8).write(to:folder.appendingPathComponent("broken.json"))
        let damaged = try await Review.check(folder:folder,subscriptions:[fc,zh],fetch:fixtureFetch)
        expect(damaged.checked == 5 && damaged.text(quiet:true).contains("2 条本机记录异常"), "bad local files")
        let invalid = folder.appendingPathComponent("ui.taplock.home.json")
        try JSONSerialization.data(withJSONObject: ["id":"ui.taplock.home","source":fc,"version":"0.0.1"]).write(to:invalid)
        let unusable = try await Review.check(folder:folder,subscriptions:[fc,zh],fetch:fixtureFetch)
        expect(unusable.checked == 5 && unusable.text(quiet:true).contains("3 条本机记录异常"), "invalid installed record skipped")
        if CommandLine.arguments.contains("--live") {
            for name in ["different.json","broken.json","ui.taplock.home.json"] { try fm.removeItem(at:folder.appendingPathComponent(name)) }
            try write("com.johndie.pulloverpro","1.0.9",zh,only:"bar",name:"PullOver Pro")
            let network = try await Review.check(folder:folder,subscriptions:[fc,zh]) { try await Review.download($0) }
            print("模拟记录 + 线上索引")
            print(network.text(quiet:false))
            if !network.warnings.isEmpty || network.checked != 5 { exit(1) }
        }
        print("PASS: \(passed) checks")
    }

    static func inventory(_ folder: URL) throws -> [String: Data] {
        let urls = try FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil)
        return try Dictionary(uniqueKeysWithValues: urls.map { ($0.lastPathComponent, try Data(contentsOf:$0)) })
    }
}

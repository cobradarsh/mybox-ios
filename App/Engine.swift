import Foundation

/// Swift side of the Go torrent engine (engine/server.go): it serves torrent files over http://127.0.0.1:<port>.
final class TorrentEngine {
    static let shared = TorrentEngine()
    private(set) var port: Int32 = 0
    private var starting = false
    private let lock = NSLock()

    struct FileEntry: Decodable { var i: Int; var path: String; var size: Int64; var done: Int64 }
    struct Info: Decodable { var ih: String; var name: String; var files: [FileEntry] }
    struct Stats: Decodable { var peers: Int?; var seeds: Int?; var total: Int?; var speed: Int64?; var done: Int64?; var size: Int64?; var hasInfo: Bool? }
    struct FileState: Decodable { var path: String; var size: Int64; var done: Int64 }
    struct EngineError: LocalizedError { var errorDescription: String? }
    struct EngineErrorBody: Decodable { var error: String }

    static let videoExtensions: Set<String> = ["mkv", "mp4", "m4v", "avi", "mov", "ts", "m2ts", "webm", "wmv", "flv", "mpg", "mpeg", "3gp", "ogv"]

    /// Starts the engine (once). `keep` = info hashes whose cached data must survive (unfinished downloads).
    func start(keep: Set<String>) {
        lock.lock()
        if port > 0 || starting { lock.unlock(); return }
        starting = true
        lock.unlock()
        DispatchQueue.global(qos: .userInitiated).async {
            Self.cleanCache(keep: keep)
            let p = strdup(Paths.torrents.path)
            let port = MBEngineStart(p)
            free(p)
            self.lock.lock()
            self.port = port > 0 ? port : 0
            self.starting = false
            self.lock.unlock()
            Diag.log("engine port \(port)")
        }
    }

    /// Deletes cached torrent data from earlier sessions.
    static func cleanCache(keep: Set<String>) {
        let fm = FileManager.default
        try? fm.createDirectory(at: Paths.torrents, withIntermediateDirectories: true)
        guard let items = try? fm.contentsOfDirectory(atPath: Paths.torrents.path) else { return }
        for name in items where name.count == 40 && name.allSatisfy({ $0.isHexDigit }) && !keep.contains(name.lowercased()) {
            try? fm.removeItem(at: Paths.torrents.appendingPathComponent(name))
        }
    }

    static func cacheSize() -> Int64 { directorySize(Paths.torrents) }

    func ready(timeout: TimeInterval = 15) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if port > 0 { return true }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return port > 0
    }

    private var base: String { "http://127.0.0.1:\(port)" }

    private func call<T: Decodable>(_ t: T.Type, _ path: String, _ query: [URLQueryItem] = [], timeout: TimeInterval = 30) async throws -> T {
        guard await ready() else { throw EngineError(errorDescription: "The torrent engine did not start.") }
        var c = URLComponents(string: base + path)!
        if !query.isEmpty { c.queryItems = query }
        var req = URLRequest(url: c.url!)
        req.timeoutInterval = timeout
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let h = resp as? HTTPURLResponse, h.statusCode != 200 {
            let msg = (try? JSONDecoder().decode(EngineErrorBody.self, from: data))?.error ?? "Torrent engine error \(h.statusCode)"
            throw EngineError(errorDescription: msg)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    func add(infoHash: String, trackers: [String], wait: Int = 60, hold: Bool = true) async throws -> Info {
        var q = [URLQueryItem(name: "src", value: infoHash), URLQueryItem(name: "wait", value: String(wait))]
        if !hold { q.append(URLQueryItem(name: "hold", value: "0")) }
        q += trackers.map { URLQueryItem(name: "tr", value: $0) }
        return try await call(Info.self, "/add", q, timeout: TimeInterval(wait + 10))
    }

    func stats(_ ih: String, file: Int?) async -> Stats? {
        try? await call(Stats.self, "/stats/\(ih)", file.map { [URLQueryItem(name: "i", value: String($0))] } ?? [], timeout: 5)
    }

    func download(_ ih: String, file: Int) async throws -> FileState {
        try await call(FileState.self, "/download/\(ih)/\(file)")
    }

    func fileState(_ ih: String, file: Int) async throws -> FileState {
        try await call(FileState.self, "/file/\(ih)/\(file)", timeout: 5)
    }

    func release(_ ih: String) {
        guard port > 0, let u = URL(string: base + "/release/\(ih)") else { return }
        URLSession.shared.dataTask(with: u).resume()
    }

    func drop(_ ih: String, purge: Bool) async {
        guard port > 0, let u = URL(string: base + "/drop/\(ih)?purge=\(purge ? 1 : 0)") else { return }
        _ = try? await URLSession.shared.data(from: u)
    }

    func streamURL(_ ih: String, file: FileEntry) -> URL {
        let name = (file.path as NSString).lastPathComponent.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "video"
        return URL(string: "\(base)/stream/\(ih)/\(file.i)/\(name)")!
    }

    /// The file the add-on meant: its index, else its filename, else the biggest video.
    static func pickFile(_ info: Info, stream: StreamItem) -> FileEntry? {
        if let i = stream.fileIdx, let f = info.files.first(where: { $0.i == i }) { return f }
        if let name = stream.behaviorHints?.filename?.lowercased(),
           let f = info.files.first(where: { ($0.path as NSString).lastPathComponent.lowercased() == name }) { return f }
        let videos = info.files.filter { videoExtensions.contains(($0.path as NSString).pathExtension.lowercased()) }
        return (videos.isEmpty ? info.files : videos).max { $0.size < $1.size }
    }
}

func directorySize(_ url: URL) -> Int64 {
    guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileAllocatedSizeKey, .isRegularFileKey]) else { return 0 }
    var total: Int64 = 0
    for case let f as URL in e {
        if let v = try? f.resourceValues(forKeys: [.fileAllocatedSizeKey, .isRegularFileKey]), v.isRegularFile == true {
            total += Int64(v.fileAllocatedSize ?? 0)
        }
    }
    return total
}

func formatBytes(_ b: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
}

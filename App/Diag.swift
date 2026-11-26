import UIKit
import SwiftUI

/// Test hooks, off unless Library/Caches/mb-diag exists when the app starts.
/// mybox://_diag/<command>?<args>; results go to Library/Caches/mb-diag.log.
enum Diag {
    static var enabled = false
    static weak var player: PlayerViewController?
    private static let logURL = Paths.caches.appendingPathComponent("mb-diag.log")
    private static let q = DispatchQueue(label: "diag")

    static func setup() {
        enabled = FileManager.default.fileExists(atPath: Paths.caches.appendingPathComponent("mb-diag").path)
        if enabled { log("launch \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "")") }
    }

    // Debrid keys travel inside add-on links (Torrentio puts "realdebrid=<key>" in its address and
    // "/resolve/realdebrid/<key>/" in its stream links). Nothing that looks like one may reach the log.
    private static let keyed = try! NSRegularExpression(
        pattern: "(realdebrid|premiumize|alldebrid|debridlink|easydebrid|offcloud|torbox|putio|highway|apikey|api_key|token)([=/:])[^/|&%\\s\"]+",
        options: [.caseInsensitive])
    private static let longToken = try! NSRegularExpression(pattern: "[A-Za-z0-9_-]{24,}")

    static func redact(_ s: String) -> String {
        let a = keyed.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "$1$2<key>")
        let ns = a as NSString
        var out = ""
        var last = 0
        for m in longToken.matches(in: a, range: NSRange(location: 0, length: ns.length)) {
            let tok = ns.substring(with: m.range)
            let infoHash = tok.count == 40 && tok.allSatisfy { $0.isHexDigit }
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            out += infoHash ? tok : "<…>"
            last = m.range.location + m.range.length
        }
        return out + ns.substring(from: last)
    }

    static func log(_ s: String) {
        guard enabled else { return }
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(redact(s))\n"
        q.async {
            if let h = try? FileHandle(forWritingTo: logURL) {
                h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
            } else {
                try? line.data(using: .utf8)!.write(to: logURL)
            }
        }
    }

    @MainActor
    static func handle(_ url: URL) {
        guard enabled else { return }
        let c = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let cmd = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var a: [String: String] = [:]
        for i in c?.queryItems ?? [] { a[i.name] = i.value ?? "" }
        log("cmd \(cmd) \(a)")
        switch cmd {
        case "state":
            let store = AddonStore.shared
            log("addons \(store.addons.map { $0.name }) home=\(store.homeCatalogs.count) search=\(store.searchCatalogs.count) error=\(store.loadError ?? "-")")
            log("engine port=\(TorrentEngine.shared.port) cache=\(TorrentEngine.cacheSize())")
            log("library box=\(LibraryStore.shared.myBox.count) continue=\(LibraryStore.shared.continueWatching.map { "\($0.meta.name)@\($0.position / 1000)" })")
            log("downloads \(DownloadManager.shared.items.map { "\($0.title) \($0.state.rawValue) \($0.received)/\($0.total) \($0.error ?? "")" })")
            log("top \(String(describing: UIApplication.topViewController().map { type(of: $0) }))")
            if let p = player { log(p.diagState) }
        case "player":
            log(player?.diagState ?? "no player")
        case "addon":
            Task {
                do { let x = try await AddonStore.shared.install(a["url"] ?? ""); log("installed \(x.name)") } catch { log("install failed \(error)") }
            }
        case "play":
            let meta = MetaItem(id: a["id"] ?? "diag", type: a["type"] ?? "movie", name: a["name"] ?? "Test")
            PlayerLauncher.play(PlaySession(meta: meta, video: nil, stream: StreamItem(url: a["url"] ?? "", name: "diag"), episodes: [], localFile: nil))
        case "torrent":
            var s = StreamItem(url: "", name: "diag torrent")
            s.url = nil
            s.infoHash = a["ih"]?.lowercased()
            s.fileIdx = a["idx"].flatMap { Int($0) }
            s.sources = a["tr"].map { ["tracker:" + $0] }
            let meta = MetaItem(id: a["id"] ?? "diagtorrent", type: "movie", name: a["name"] ?? "Torrent test")
            PlayerLauncher.play(PlaySession(meta: meta, video: nil, stream: s, episodes: [], localFile: nil))
        case "seek":
            player?.seek(toMs: Int(a["ms"] ?? "0") ?? 0)
        case "gestures":
            log(player?.diagGestures ?? "no player")
        case "controls":
            player?.showControls(autoHide: false)
        case "close":
            player?.close()
        case "tab":
            Router.shared.tab = Int(a["i"] ?? "0") ?? 0
        case "open":
            let m = MetaItem(id: a["id"] ?? "", type: a["type"] ?? "movie", name: a["name"] ?? "")
            Router.shared.tab = 0
            Router.shared.homePath.append(MetaRoute(m))
        case "back":
            if !Router.shared.homePath.isEmpty { Router.shared.homePath.removeLast() }
        case "dismiss":
            UIApplication.topViewController()?.dismiss(animated: false)
        case "detailplay":
            // On an open detail page: tap Play, then pick source i (q = 2160/1080/720/480 to choose within a quality).
            Router.shared.diagPlay = Router.DiagPlay(index: Int(a["i"] ?? "0") ?? 0, quality: Int(a["q"] ?? "0") ?? 0)
        case "forget":
            let n = LibraryStore.shared.forget(metaId: a["meta"] ?? "", within: Double(a["mins"] ?? "60").map { $0 * 60 } ?? 3600)
            log("forgot \(n) progress entries of \(a["meta"] ?? "")")
        case "snapshot":
            snapshot(a["name"] ?? "snap")
        default:
            log("unknown command")
        }
    }

    @MainActor
    static func snapshot(_ name: String) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let w = scenes.flatMap({ $0.windows }).first(where: { $0.isKeyWindow }) else { log("snapshot: no window"); return }
        let r = UIGraphicsImageRenderer(bounds: w.bounds)
        let img = r.image { _ in w.drawHierarchy(in: w.bounds, afterScreenUpdates: true) }
        let u = Paths.caches.appendingPathComponent("mb-snap-\(name).png")
        try? img.pngData()?.write(to: u)
        log("snapshot \(u.lastPathComponent) \(Int(w.bounds.width))x\(Int(w.bounds.height))")
    }
}

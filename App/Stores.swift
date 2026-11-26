import Foundation
import Combine

enum Paths {
    static let support: URL = {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MyBox", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
    static let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    static let torrents = caches.appendingPathComponent("torrents", isDirectory: true)
    static let downloads: URL = {
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
}

func loadJSON<T: Decodable>(_ t: T.Type, _ name: String) -> T? {
    guard let d = try? Data(contentsOf: Paths.support.appendingPathComponent(name)) else { return nil }
    return try? JSONDecoder().decode(T.self, from: d)
}

func saveJSON<T: Encodable>(_ v: T, _ name: String) {
    guard let d = try? JSONEncoder().encode(v) else { return }
    try? d.write(to: Paths.support.appendingPathComponent(name), options: .atomic)
}

// MARK: - Add-ons

@MainActor
final class AddonStore: ObservableObject {
    static let shared = AddonStore()
    static let defaults = [
        "https://v3-cinemeta.strem.io/manifest.json",
        "https://opensubtitles-v3.strem.io/manifest.json",
    ]

    @Published private(set) var addons: [Addon] = []
    @Published var loadError: String?
    @Published private(set) var revision = 0

    private init() {
        addons = loadJSON([Addon].self, "addons.json") ?? []
    }

    func bootstrap() async {
        if addons.isEmpty && !UserDefaults.standard.bool(forKey: "addons.seeded") {
            var got: [Addon] = []
            for u in Self.defaults { if let a = try? await AddonAPI.fetchManifest(u) { got.append(a) } }
            if got.count == Self.defaults.count { UserDefaults.standard.set(true, forKey: "addons.seeded") }
            if got.isEmpty { loadError = "Failed to load add-ons. Check the internet connection."; return }
            addons = got
            save()
        } else {
            await refreshManifests()
        }
        loadError = nil
    }

    /// Picks up catalog changes the add-ons made since last time.
    func refreshManifests() async {
        var changed = false
        for (i, a) in addons.enumerated() {
            if let fresh = try? await AddonAPI.fetchManifest(a.transportUrl), fresh.manifest != a.manifest, i < addons.count, addons[i].id == a.id {
                addons[i] = fresh
                changed = true
            }
        }
        if changed { save() }
    }

    func install(_ raw: String) async throws -> Addon {
        let a = try await AddonAPI.fetchManifest(raw)
        if let i = addons.firstIndex(where: { $0.transportUrl == a.transportUrl }) {
            addons[i] = a
        } else {
            addons.append(a)
        }
        UserDefaults.standard.set(true, forKey: "addons.seeded")
        save()
        return a
    }

    func remove(_ a: Addon) {
        addons.removeAll { $0.id == a.id }
        UserDefaults.standard.set(true, forKey: "addons.seeded")
        save()
    }

    func move(from: IndexSet, to: Int) {
        addons.move(fromOffsets: from, toOffset: to)
        save()
    }

    private func save() {
        saveJSON(addons, "addons.json")
        revision += 1
    }

    struct CatalogRef: Hashable, Identifiable {
        var addon: Addon
        var catalog: CatalogDef
        var id: String { addon.id + "|" + catalog.type + "|" + catalog.id }
        var title: String {
            let typeName = catalog.type == "movie" ? "Movies" : catalog.type == "series" ? "TV Shows" : catalog.type.capitalized
            let n = catalog.name ?? catalog.id.capitalized
            return n.localizedCaseInsensitiveContains(typeName) ? n : "\(n) \(typeName)"
        }
    }

    /// Catalogs that can be shown without picking anything first.
    var homeCatalogs: [CatalogRef] {
        addons.flatMap { a in
            a.manifest.catalogs.filter { $0.requiredExtras.isEmpty }.map { CatalogRef(addon: a, catalog: $0) }
        }
    }
    var searchCatalogs: [CatalogRef] {
        addons.flatMap { a in a.manifest.catalogs.filter { $0.supports("search") && $0.requiredExtras.subtracting(["search"]).isEmpty }.map { CatalogRef(addon: a, catalog: $0) } }
    }
    func metaAddon(type: String, id: String, prefer: String? = nil) -> Addon? {
        let ok = addons.filter { $0.manifest.supports("meta", type: type, id: id) }
        if let p = prefer, let a = ok.first(where: { $0.base == p }) { return a }
        return ok.first
    }
    func streamAddons(type: String, id: String) -> [Addon] {
        addons.filter { $0.manifest.supports("stream", type: type, id: id) }
    }
    func subtitleAddons(type: String, id: String) -> [Addon] {
        addons.filter { $0.manifest.supports("subtitles", type: type, id: id) }
    }
    func addon(base: String) -> Addon? { addons.first { $0.base == base } }
}

// MARK: - Library: My Box, progress, watched

struct WatchProgress: Codable, Hashable, Identifiable {
    var videoId: String
    var meta: MetaItem          // lite
    var season: Int?
    var episode: Int?
    var episodeTitle: String?
    var position: Int           // ms
    var duration: Int           // ms
    var updatedAt: Date
    var stream: StreamItem?     // the source it was playing, to resume with one tap
    var id: String { videoId }
    var fraction: Double { duration > 0 ? min(1, Double(position) / Double(duration)) : 0 }
    var finished: Bool { duration > 0 && Double(position) >= Double(duration) * 0.92 }
}

@MainActor
final class LibraryStore: ObservableObject {
    static let shared = LibraryStore()

    @Published private(set) var myBox: [MetaItem] = []
    @Published private(set) var progress: [String: WatchProgress] = [:]
    @Published private(set) var watched: Set<String> = []
    @Published private(set) var hiddenFromContinue: Set<String> = []   // meta ids

    private struct Saved: Codable {
        var myBox: [MetaItem]
        var progress: [String: WatchProgress]
        var watched: Set<String>
        var hidden: Set<String>?
    }

    private init() {
        if let s = loadJSON(Saved.self, "library.json") {
            myBox = s.myBox; progress = s.progress; watched = s.watched; hiddenFromContinue = s.hidden ?? []
        }
    }

    private var saveWork: DispatchWorkItem?
    private func save() {
        saveWork?.cancel()
        let s = Saved(myBox: myBox, progress: progress, watched: watched, hidden: hiddenFromContinue)
        let w = DispatchWorkItem { saveJSON(s, "library.json") }
        saveWork = w
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5, execute: w)
    }

    func inBox(_ id: String) -> Bool { myBox.contains { $0.id == id } }
    func toggleBox(_ m: MetaItem) {
        if inBox(m.id) { myBox.removeAll { $0.id == m.id } } else { myBox.insert(m.lite, at: 0) }
        save()
    }

    func record(videoId: String, meta: MetaItem, video: Video?, position: Int, duration: Int, stream: StreamItem?) {
        guard duration > 0 || position > 0 else { return }
        var p = WatchProgress(videoId: videoId, meta: meta.lite, season: video?.season, episode: video?.episode,
                              episodeTitle: video?.title, position: position, duration: duration, updatedAt: Date(), stream: stream)
        if p.stream?.isTorrent == false, p.stream?.url?.hasPrefix("file:") == true { p.stream = nil }
        progress[videoId] = p
        if p.finished { watched.insert(videoId) }
        hiddenFromContinue.remove(meta.id)
        save()
    }

    func setWatched(_ videoId: String, _ on: Bool) {
        if on { watched.insert(videoId) } else { watched.remove(videoId); progress[videoId] = nil }
        save()
    }

    /// Drops progress of a title recorded in the last `seconds` (test cleanup); older progress stays.
    func forget(metaId: String, within seconds: TimeInterval) -> Int {
        let cut = Date().addingTimeInterval(-seconds)
        let gone = progress.values.filter { $0.meta.id == metaId && $0.updatedAt >= cut }.map { $0.videoId }
        for v in gone { progress[v] = nil; watched.remove(v) }
        save()
        return gone.count
    }

    func removeFromContinue(metaId: String) {
        hiddenFromContinue.insert(metaId)
        save()
    }

    func resumePosition(_ videoId: String) -> Int? {
        guard let p = progress[videoId], p.position > 30_000, !p.finished else { return nil }
        return p.position
    }

    /// Latest unfinished thing per title, newest first.
    var continueWatching: [WatchProgress] {
        var best: [String: WatchProgress] = [:]
        for p in progress.values {
            if let b = best[p.meta.id], b.updatedAt > p.updatedAt { continue }
            best[p.meta.id] = p
        }
        return best.values
            .filter { !hiddenFromContinue.contains($0.meta.id) && $0.position > 30_000 && !$0.finished }
            .sorted { $0.updatedAt > $1.updatedAt }
    }
}

// MARK: - Settings

@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    private let d = UserDefaults.standard

    @Published var subtitleLanguage: String { didSet { d.set(subtitleLanguage, forKey: "subLang") } }   // "" = off
    @Published var subtitleSize: Int { didSet { d.set(subtitleSize, forKey: "subSize") } }               // 0 small, 1 medium, 2 large
    @Published var autoplayNext: Bool { didSet { d.set(autoplayNext, forKey: "autoplayNext") } }
    @Published var skipIntroSeconds: Int { didSet { d.set(skipIntroSeconds, forKey: "skipIntro") } }
    @Published var bufferMs: Int { didSet { d.set(bufferMs, forKey: "bufferMs") } }
    @Published var recentSearches: [String] { didSet { d.set(recentSearches, forKey: "recentSearches") } }

    private init() {
        subtitleLanguage = d.string(forKey: "subLang") ?? ""
        subtitleSize = d.object(forKey: "subSize") as? Int ?? 1
        autoplayNext = d.object(forKey: "autoplayNext") as? Bool ?? true
        skipIntroSeconds = d.object(forKey: "skipIntro") as? Int ?? 85
        bufferMs = d.object(forKey: "bufferMs") as? Int ?? 3000
        recentSearches = d.stringArray(forKey: "recentSearches") ?? []
    }

    func addRecent(_ q: String) {
        let t = q.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        recentSearches.removeAll { $0.caseInsensitiveCompare(t) == .orderedSame }
        recentSearches.insert(t, at: 0)
        if recentSearches.count > 12 { recentSearches.removeLast(recentSearches.count - 12) }
    }
}

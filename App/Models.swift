import Foundation

// Stremio add-on protocol types, decoded leniently: add-ons send numbers as strings and the other way round,
// and one bad entry must not lose the rest of a list.

struct AnyCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int?
    init(_ s: String) { stringValue = s }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { stringValue = String(intValue); self.intValue = intValue }
}

extension KeyedDecodingContainer where K == AnyCodingKey {
    func str(_ k: String) -> String? {
        let key = AnyCodingKey(k)
        if let s = try? decodeIfPresent(String.self, forKey: key) { return s }
        if let i = try? decodeIfPresent(Int.self, forKey: key) { return String(i) }
        if let d = try? decodeIfPresent(Double.self, forKey: key) { return String(d) }
        return nil
    }
    func int(_ k: String) -> Int? {
        let key = AnyCodingKey(k)
        if let i = try? decodeIfPresent(Int.self, forKey: key) { return i }
        if let d = try? decodeIfPresent(Double.self, forKey: key) { return Int(d) }
        if let s = try? decodeIfPresent(String.self, forKey: key) { return Int(s) }
        return nil
    }
    func int64(_ k: String) -> Int64? {
        let key = AnyCodingKey(k)
        if let i = try? decodeIfPresent(Int64.self, forKey: key) { return i }
        if let d = try? decodeIfPresent(Double.self, forKey: key) { return Int64(d) }
        if let s = try? decodeIfPresent(String.self, forKey: key) { return Int64(s) }
        return nil
    }
    func bool(_ k: String) -> Bool? {
        let key = AnyCodingKey(k)
        if let b = try? decodeIfPresent(Bool.self, forKey: key) { return b }
        if let i = try? decodeIfPresent(Int.self, forKey: key) { return i != 0 }
        return nil
    }
    func strs(_ k: String) -> [String]? {
        let key = AnyCodingKey(k)
        if let a = try? decodeIfPresent(LossyArray<String>.self, forKey: key) { return a.items }
        if let s = try? decodeIfPresent(String.self, forKey: key) {
            return s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        return nil
    }
    func list<T: Decodable>(_ t: T.Type, _ k: String) -> [T]? {
        (try? decodeIfPresent(LossyArray<T>.self, forKey: AnyCodingKey(k)))?.items
    }
    func obj<T: Decodable>(_ t: T.Type, _ k: String) -> T? {
        (try? decodeIfPresent(T.self, forKey: AnyCodingKey(k))) ?? nil
    }
}

struct SkipValue: Decodable { init(from decoder: Decoder) throws {} }

struct LossyArray<T: Decodable>: Decodable {
    var items: [T]
    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        var out: [T] = []
        while !c.isAtEnd {
            if let v = try? c.decode(T.self) { out.append(v) } else { _ = try? c.decode(SkipValue.self) }
        }
        items = out
    }
}

// MARK: - Manifest

struct CatalogExtra: Codable, Hashable {
    var name: String
    var isRequired: Bool?
    var options: [String]?
}

struct CatalogDef: Codable, Hashable {
    var type: String
    var id: String
    var name: String?
    var extra: [CatalogExtra]?
    var extraRequired: [String]?
    var extraSupported: [String]?

    var requiredExtras: Set<String> {
        var s = Set(extraRequired ?? [])
        for e in extra ?? [] where e.isRequired == true { s.insert(e.name) }
        return s
    }
    func supports(_ extraName: String) -> Bool {
        (extra ?? []).contains { $0.name == extraName } || (extraSupported ?? []).contains(extraName)
    }
    var genres: [String] { (extra ?? []).first { $0.name == "genre" }?.options ?? [] }
}

struct ManifestResource: Codable, Hashable {
    var name: String
    var types: [String]?
    var idPrefixes: [String]?

    init(name: String, types: [String]? = nil, idPrefixes: [String]? = nil) {
        self.name = name; self.types = types; self.idPrefixes = idPrefixes
    }
    init(from decoder: Decoder) throws {
        if let s = try? decoder.singleValueContainer().decode(String.self) {
            name = s; types = nil; idPrefixes = nil; return
        }
        let c = try decoder.container(keyedBy: AnyCodingKey.self)
        guard let n = c.str("name") else { throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "resource without name")) }
        name = n
        types = c.strs("types")
        idPrefixes = c.strs("idPrefixes")
    }
}

struct Manifest: Codable, Hashable {
    var id: String
    var version: String?
    var name: String
    var description: String?
    var logo: String?
    var types: [String]
    var catalogs: [CatalogDef]
    var resources: [ManifestResource]
    var idPrefixes: [String]?
    var configurationRequired: Bool

    enum CodingKeys: String, CodingKey { case id, version, name, description, logo, types, catalogs, resources, idPrefixes, configurationRequired }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyCodingKey.self)
        guard let id = c.str("id"), let name = c.str("name") else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "not a manifest"))
        }
        self.id = id
        self.name = name
        version = c.str("version")
        description = c.str("description")
        logo = c.str("logo")
        types = c.strs("types") ?? []
        catalogs = c.list(CatalogDef.self, "catalogs") ?? []
        resources = c.list(ManifestResource.self, "resources") ?? []
        idPrefixes = c.strs("idPrefixes")
        if let saved = c.bool("configurationRequired") {
            configurationRequired = saved
        } else {
            struct Hints: Decodable { var configurationRequired: Bool? }
            configurationRequired = c.obj(Hints.self, "behaviorHints")?.configurationRequired ?? false
        }
    }

    /// Whether the add-on answers `resource` requests for this type and id.
    func supports(_ resource: String, type: String, id: String) -> Bool {
        guard let r = resources.first(where: { $0.name == resource }) else { return false }
        let types = r.types ?? self.types
        if !types.isEmpty && !types.contains(type) { return false }
        let prefixes = r.idPrefixes ?? idPrefixes
        if let p = prefixes, !p.isEmpty { return p.contains { id.hasPrefix($0) } }
        return true
    }
}

struct Addon: Codable, Hashable, Identifiable {
    var transportUrl: String
    var manifest: Manifest
    var id: String { transportUrl }
    var base: String {
        var s = transportUrl
        if s.hasSuffix("/manifest.json") { s.removeLast("/manifest.json".count) }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }
    var name: String { manifest.name }
}

// MARK: - Meta

struct Trailer: Codable, Hashable {
    var source: String
    var type: String?
}

struct Video: Codable, Hashable, Identifiable {
    var id: String
    var title: String?
    var season: Int?
    var episode: Int?
    var released: String?
    var thumbnail: String?
    var overview: String?

    enum CodingKeys: String, CodingKey { case id, title, season, episode, released, thumbnail, overview }

    init(id: String, title: String?, season: Int?, episode: Int?) {
        self.id = id; self.title = title; self.season = season; self.episode = episode
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyCodingKey.self)
        guard let id = c.str("id") else { throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "video without id")) }
        self.id = id
        title = c.str("title") ?? c.str("name")
        season = c.int("season")
        episode = c.int("episode") ?? c.int("number")
        released = c.str("released") ?? c.str("firstAired")
        thumbnail = c.str("thumbnail")
        overview = c.str("overview") ?? c.str("description")
    }

    var displayTitle: String {
        if let t = title, !t.isEmpty { return t }
        return "Episode \(episode ?? 0)"
    }
    var code: String {
        guard let s = season, let e = episode else { return "" }
        return "S\(s) E\(e)"
    }
    var releasedDate: Date? { released.flatMap(parseISODate) }
}

func parseISODate(_ s: String) -> Date? {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: s) { return d }
    f.formatOptions = [.withInternetDateTime]
    if let d = f.date(from: s) { return d }
    f.formatOptions = [.withFullDate]
    return f.date(from: String(s.prefix(10)))
}

struct MetaItem: Codable, Hashable, Identifiable {
    var id: String
    var type: String
    var name: String
    var poster: String?
    var background: String?
    var logo: String?
    var description: String?
    var releaseInfo: String?
    var runtime: String?
    var genres: [String]?
    var imdbRating: String?
    var cast: [String]?
    var director: [String]?
    var writer: [String]?
    var trailers: [Trailer]?
    var videos: [Video]?
    var awards: String?
    var country: String?

    enum CodingKeys: String, CodingKey {
        case id, type, name, poster, background, logo, description, releaseInfo, runtime, genres, imdbRating, cast, director, writer, trailers, videos, awards, country
    }

    init(id: String, type: String, name: String, poster: String? = nil, background: String? = nil) {
        self.id = id; self.type = type; self.name = name; self.poster = poster; self.background = background
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyCodingKey.self)
        guard let id = c.str("id") ?? c.str("imdb_id"), let name = c.str("name") else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "meta without id/name"))
        }
        self.id = id
        self.name = name
        type = c.str("type") ?? "movie"
        poster = c.str("poster")
        background = c.str("background")
        logo = c.str("logo")
        description = c.str("description")
        releaseInfo = c.str("releaseInfo") ?? c.str("year")
        runtime = c.str("runtime")
        genres = c.strs("genres") ?? c.strs("genre")
        imdbRating = c.str("imdbRating")
        cast = c.strs("cast")
        director = c.strs("director")
        writer = c.strs("writer")
        trailers = c.list(Trailer.self, "trailers")
        videos = c.list(Video.self, "videos")
        awards = c.str("awards")
        country = c.str("country")
    }

    /// Only what a card needs (for My Box and Continue Watching).
    var lite: MetaItem {
        var m = MetaItem(id: id, type: type, name: name, poster: poster, background: background)
        m.releaseInfo = releaseInfo
        m.logo = logo
        m.imdbRating = imdbRating
        m.genres = genres
        return m
    }

    var isSeries: Bool { type == "series" || type == "anime" || type == "tv" && (videos?.count ?? 0) > 1 }

    /// Episodes in watching order; specials (season 0) last.
    var episodes: [Video] {
        (videos ?? []).sorted { a, b in
            let sa = a.season ?? 0, sb = b.season ?? 0
            if (sa == 0) != (sb == 0) { return sb == 0 }
            if sa != sb { return sa < sb }
            return (a.episode ?? 0) < (b.episode ?? 0)
        }
    }
    var seasons: [Int] {
        let s = Set((videos ?? []).compactMap { $0.season })
        return s.sorted { a, b in (a == 0) != (b == 0) ? b == 0 : a < b }
    }
    var year: String? { releaseInfo.map { String($0.prefix(4)) } }
}

// MARK: - Streams and subtitles

struct StreamHints: Codable, Hashable {
    var bingeGroup: String?
    var notWebReady: Bool?
    var filename: String?
    var videoSize: Int64?
    var requestHeaders: [String: String]?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyCodingKey.self)
        bingeGroup = c.str("bingeGroup")
        notWebReady = c.bool("notWebReady")
        filename = c.str("filename")
        videoSize = c.int64("videoSize")
        struct Proxy: Decodable { var request: [String: String]? }
        requestHeaders = c.obj(Proxy.self, "proxyHeaders")?.request ?? c.obj([String: String].self, "requestHeaders")
    }
    enum CodingKeys: String, CodingKey { case bingeGroup, notWebReady, filename, videoSize, requestHeaders }
}

struct SubtitleItem: Codable, Hashable, Identifiable {
    var id: String
    var url: String
    var lang: String

    init(id: String, url: String, lang: String) { self.id = id; self.url = url; self.lang = lang }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyCodingKey.self)
        guard let url = c.str("url") else { throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "subtitle without url")) }
        self.url = url
        id = c.str("id") ?? url
        lang = c.str("lang") ?? "und"
    }
    enum CodingKeys: String, CodingKey { case id, url, lang }
}

struct StreamItem: Codable, Hashable, Identifiable {
    var url: String?
    var infoHash: String?
    var fileIdx: Int?
    var ytId: String?
    var externalUrl: String?
    var name: String?
    var title: String?
    var sources: [String]?
    var behaviorHints: StreamHints?
    var subtitles: [SubtitleItem]?
    var addonName: String = ""
    var addonBase: String = ""

    enum CodingKeys: String, CodingKey {
        case url, infoHash, fileIdx, ytId, externalUrl, name, title, sources, behaviorHints, subtitles, addonName, addonBase
    }

    init(url: String, name: String, title: String? = nil) { self.url = url; self.name = name; self.title = title }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyCodingKey.self)
        url = c.str("url")
        // A real info hash is 40 hex digits; anything else would make a broken engine URL.
        infoHash = c.str("infoHash")?.lowercased().trimmingCharacters(in: .whitespaces)
        if let h = infoHash, h.count != 40 || !h.allSatisfy({ $0.isHexDigit }) { infoHash = nil }
        fileIdx = c.int("fileIdx")
        ytId = c.str("ytId")
        externalUrl = c.str("externalUrl")
        name = c.str("name")
        title = c.str("title") ?? c.str("description")
        sources = c.strs("sources")
        behaviorHints = c.obj(StreamHints.self, "behaviorHints")
        subtitles = c.list(SubtitleItem.self, "subtitles")
        addonName = c.str("addonName") ?? ""
        addonBase = c.str("addonBase") ?? ""
        if url == nil && infoHash == nil && ytId == nil && externalUrl == nil {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "stream with nothing to play"))
        }
    }

    var id: String {
        let what = url ?? infoHash.map { "\($0):\(fileIdx ?? -1)" } ?? ytId ?? externalUrl ?? ""
        return addonBase + "|" + what + "|" + (title ?? name ?? "")
    }
    var isTorrent: Bool { url == nil && infoHash != nil }
    var isPlayable: Bool { url != nil || infoHash != nil }
    var trackers: [String] {
        (sources ?? []).compactMap { s in s.hasPrefix("tracker:") ? String(s.dropFirst("tracker:".count)) : nil }
    }
    var text: String { [name, title].compactMap { $0 }.joined(separator: " ") }

    /// 2160 / 1080 / 720 / 480 from the add-on's text, 0 when unknown.
    var quality: Int {
        let t = text.lowercased()
        if t.contains("2160") || t.contains("4k") || t.contains("uhd") { return 2160 }
        if t.contains("1080") { return 1080 }
        if t.contains("720") { return 720 }
        if t.contains("480") || t.contains("360") || t.contains("sd") && !t.contains("hdr") { return 480 }
        return 0
    }
    var qualityLabel: String {
        switch quality { case 2160: return "4K"; case 1080: return "1080p"; case 720: return "720p"; case 480: return "SD"; default: return "" }
    }
}

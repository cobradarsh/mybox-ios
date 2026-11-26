import Foundation

enum AddonError: LocalizedError {
    case notManifest, http(Int), badURL
    var errorDescription: String? {
        switch self {
        case .notManifest: return "That link isn't a Stremio add-on manifest."
        case .http(let c): return "The add-on answered with error \(c)."
        case .badURL: return "Invalid link."
        }
    }
}

enum AddonAPI {
    static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 20
        c.timeoutIntervalForResource = 40
        c.requestCachePolicy = .useProtocolCachePolicy
        c.httpAdditionalHeaders = ["User-Agent": "MyBox/1.0 (iOS)"]
        return URLSession(configuration: c)
    }()

    /// stremio://host/x/manifest.json → https://host/x/manifest.json; a bare base URL gets /manifest.json.
    static func normalizeManifestURL(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("stremio://") { s = "https://" + s.dropFirst("stremio://".count) }
        if !s.lowercased().hasPrefix("http://") && !s.lowercased().hasPrefix("https://") { s = "https://" + s }
        guard let u = URL.lenient(s), var comps = URLComponents(url: u, resolvingAgainstBaseURL: false), comps.host != nil else { return nil }
        let path = comps.percentEncodedPath
        if !path.hasSuffix("manifest.json") {
            comps.percentEncodedPath = (path.hasSuffix("/") ? path : path + "/") + "manifest.json"
        }
        return comps.string
    }

    static func getData(_ url: URL) async throws -> Data {
        let (data, resp) = try await session.data(from: url)
        if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) { throw AddonError.http(h.statusCode) }
        return data
    }

    static func get<T: Decodable>(_ t: T.Type, _ url: URL) async throws -> T {
        let data = try await getData(url)
        return try JSONDecoder().decode(T.self, from: data)
    }

    static func fetchManifest(_ raw: String) async throws -> Addon {
        guard let s = normalizeManifestURL(raw), let url = URL.lenient(s) else { throw AddonError.badURL }
        do {
            let m = try await get(Manifest.self, url)
            return Addon(transportUrl: s, manifest: m)
        } catch is DecodingError {
            throw AddonError.notManifest
        }
    }

    // ASCII only: CharacterSet.alphanumerics also holds non-Latin letters, which iOS 16 then refuses in a URL.
    static let pathAllowed = CharacterSet(charactersIn: URL.asciiAlphanumerics + "-._~:@!$'()*,;")
    static let valueAllowed = CharacterSet(charactersIn: URL.asciiAlphanumerics + "-._~")

    static func resourceURL(_ addon: Addon, _ resource: String, _ type: String, _ id: String, extra: [(String, String)] = []) -> URL? {
        var s = addon.base + "/" + resource + "/" + (type.addingPercentEncoding(withAllowedCharacters: pathAllowed) ?? type)
            + "/" + (id.addingPercentEncoding(withAllowedCharacters: pathAllowed) ?? id)
        if !extra.isEmpty {
            s += "/" + extra.map { k, v in "\(k)=\(v.addingPercentEncoding(withAllowedCharacters: valueAllowed) ?? v)" }.joined(separator: "&")
        }
        return URL.lenient(s + ".json")
    }

    static func catalog(_ addon: Addon, _ cat: CatalogDef, extra: [(String, String)] = []) async throws -> [MetaItem] {
        guard let url = resourceURL(addon, "catalog", cat.type, cat.id, extra: extra) else { throw AddonError.badURL }
        struct R: Decodable { var metas: LossyArray<MetaItem>? }
        return try await get(R.self, url).metas?.items ?? []
    }

    static func meta(_ addon: Addon, type: String, id: String) async throws -> MetaItem? {
        guard let url = resourceURL(addon, "meta", type, id) else { throw AddonError.badURL }
        struct R: Decodable { var meta: MetaItem? }
        return try await get(R.self, url).meta
    }

    static func streams(_ addon: Addon, type: String, id: String) async throws -> [StreamItem] {
        guard let url = resourceURL(addon, "stream", type, id) else { throw AddonError.badURL }
        struct R: Decodable { var streams: LossyArray<StreamItem>? }
        var out = try await get(R.self, url).streams?.items ?? []
        for i in out.indices { out[i].addonName = addon.name; out[i].addonBase = addon.base }
        return out
    }

    static func subtitles(_ addon: Addon, type: String, id: String) async throws -> [SubtitleItem] {
        guard let url = resourceURL(addon, "subtitles", type, id) else { throw AddonError.badURL }
        struct R: Decodable { var subtitles: LossyArray<SubtitleItem>? }
        return try await get(R.self, url).subtitles?.items ?? []
    }
}

extension URL {
    static let asciiAlphanumerics = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
    /// Everything a URL may hold as is, plus "%" so escapes already in the text stay as they are.
    static let lenientAllowed = CharacterSet(charactersIn: asciiAlphanumerics + "-._~:/?#[]@!$&'()*+,;=%")

    /// iOS 16's URL(string:) refuses links with characters such as "|" (Torrentio puts its options, the debrid key
    /// among them, into the link that way) or spaces; iOS 17 escapes them itself. This escapes them on 16 too.
    static func lenient(_ raw: String) -> URL? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let u = URL(string: s) { return u }
        guard let e = s.addingPercentEncoding(withAllowedCharacters: lenientAllowed) else { return nil }
        return URL(string: e)
    }
}

// Language names for the three-letter codes subtitle add-ons use.
enum Languages {
    static let common: [(String, String)] = [
        ("eng", "English"), ("hin", "Hindi"), ("tam", "Tamil"), ("tel", "Telugu"), ("mal", "Malayalam"),
        ("kan", "Kannada"), ("ben", "Bengali"), ("mar", "Marathi"), ("urd", "Urdu"), ("ara", "Arabic"),
        ("spa", "Spanish"), ("fre", "French"), ("ger", "German"), ("ita", "Italian"), ("por", "Portuguese"),
        ("pob", "Portuguese (Brazil)"), ("rus", "Russian"), ("tur", "Turkish"), ("jpn", "Japanese"),
        ("kor", "Korean"), ("chi", "Chinese"), ("zho", "Chinese"), ("ind", "Indonesian"), ("may", "Malay"),
        ("tha", "Thai"), ("vie", "Vietnamese"), ("dut", "Dutch"), ("pol", "Polish"), ("swe", "Swedish"),
        ("nor", "Norwegian"), ("dan", "Danish"), ("fin", "Finnish"), ("gre", "Greek"), ("heb", "Hebrew"),
        ("per", "Persian"), ("rum", "Romanian"), ("hun", "Hungarian"), ("cze", "Czech"), ("ukr", "Ukrainian"),
        ("bul", "Bulgarian"), ("hrv", "Croatian"), ("srp", "Serbian"), ("slv", "Slovenian"), ("est", "Estonian"),
    ]
    static func name(_ code: String) -> String {
        let c = code.lowercased()
        if let n = common.first(where: { $0.0 == c })?.1 { return n }
        if let n = Locale(identifier: "en").localizedString(forLanguageCode: c) { return n }
        return code
    }
}

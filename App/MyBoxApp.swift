import SwiftUI
import UIKit

@main
struct MyBoxApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var addons = AddonStore.shared
    @StateObject private var library = LibraryStore.shared
    @StateObject private var settings = AppSettings.shared
    @StateObject private var downloads = DownloadManager.shared
    @StateObject private var router = Router.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(addons)
                .environmentObject(library)
                .environmentObject(settings)
                .environmentObject(downloads)
                .environmentObject(router)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
                .onOpenURL { url in Router.shared.open(url) }
                .task { await addons.bootstrap() }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientationMask: UIInterfaceOrientationMask = .portrait

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        URLCache.shared = URLCache(memoryCapacity: 48 << 20, diskCapacity: 400 << 20, diskPath: "http")
        Diag.setup()
        TorrentEngine.shared.start(keep: DownloadManager.shared.activeTorrentHashes)
        DownloadManager.shared.start()
        return true
    }

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.orientationMask
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        DownloadManager.shared.backgroundCompletion = completionHandler
    }
}

enum Theme {
    static let accent = Color(red: 1.0, green: 0.63, blue: 0.16)
    static let accentUI = UIColor(red: 1.0, green: 0.63, blue: 0.16, alpha: 1)
    static let card = Color(white: 0.11)
    static let background = Color.black
}

/// Navigation targets and the jobs other screens hand to the tab bar.
struct MetaRoute: Hashable {
    var type: String
    var id: String
    var name: String
    var poster: String?
    var background: String?
    var addonBase: String?

    init(_ m: MetaItem, addonBase: String? = nil) {
        type = m.type; id = m.id; name = m.name; poster = m.poster; background = m.background; self.addonBase = addonBase
    }
    var preview: MetaItem { MetaItem(id: id, type: type, name: name, poster: poster, background: background) }
}

@MainActor
final class Router: ObservableObject {
    static let shared = Router()
    @Published var tab = 0
    @Published var homePath = NavigationPath()
    @Published var searchPath = NavigationPath()
    @Published var boxPath = NavigationPath()
    @Published var installPrompt: String?
    /// Test hook: tap Play on the open detail page and pick source `index` (of quality `quality`, 0 = any).
    struct DiagPlay: Equatable { var index: Int; var quality: Int }
    @Published var diagPlay: DiagPlay?

    func show(_ r: MetaRoute) {
        switch tab {
        case 1: searchPath.append(r)
        case 2: boxPath.append(r)
        default: tab = 0; homePath.append(r)
        }
    }

    func open(_ url: URL) {
        let s = url.absoluteString
        if url.scheme == "mybox", url.host == "_diag" { Diag.handle(url); return }
        if url.scheme == "stremio" || s.hasSuffix("manifest.json") {
            installPrompt = s
            tab = 4
        }
    }
}

// MARK: - Images

final class ImageCache {
    static let shared = ImageCache()
    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 80 << 20
        return c
    }()
    func get(_ k: String) -> UIImage? { cache.object(forKey: k as NSString) }
    func set(_ k: String, _ img: UIImage) {
        cache.setObject(img, forKey: k as NSString, cost: Int(img.size.width * img.size.height * img.scale * img.scale * 4))
    }

    func load(_ s: String, maxPixel: CGFloat) async -> UIImage? {
        let key = "\(s)#\(Int(maxPixel))"
        if let i = get(key) { return i }
        guard let u = URL.lenient(s), let got = try? await URLSession.shared.data(from: u) else { return nil }
        let data = got.0
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                                     kCGImageSourceCreateThumbnailWithTransform: true]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let img = UIImage(cgImage: cg)
        set(key, img)
        return img
    }
}

struct RemoteImage: View {
    var url: String?
    var maxPixel: CGFloat = 500
    var mode: ContentMode = .fill
    var plain = false
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Rectangle().fill(plain ? Color.clear : Theme.card)
            if let img = image {
                Image(uiImage: img).resizable().aspectRatio(contentMode: mode).transition(.opacity)
            }
        }
        .task(id: url) {
            guard let u = url, !u.isEmpty else { image = nil; return }
            if let c = ImageCache.shared.get("\(u)#\(Int(maxPixel))") { image = c; return }
            image = nil
            let img = await ImageCache.shared.load(u, maxPixel: maxPixel)
            withAnimation(.easeOut(duration: 0.2)) { image = img }
        }
    }
}

/// A picture that fills a box of the given height and the offered width, cropped, never wider than the screen.
struct BannerImage: View {
    var url: String?
    var height: CGFloat
    var maxPixel: CGFloat = 1200
    var body: some View {
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .overlay(RemoteImage(url: url, maxPixel: maxPixel))
            .clipped()
    }
}

extension View {
    /// The shared stores, for SwiftUI screens shown from UIKit.
    @MainActor func withStores() -> some View {
        self.environmentObject(AddonStore.shared)
            .environmentObject(LibraryStore.shared)
            .environmentObject(AppSettings.shared)
            .environmentObject(DownloadManager.shared)
            .environmentObject(Router.shared)
            .preferredColorScheme(.dark)
            .tint(Theme.accent)
    }
}

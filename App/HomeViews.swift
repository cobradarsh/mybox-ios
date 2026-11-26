import SwiftUI

struct RootView: View {
    @EnvironmentObject var router: Router

    var body: some View {
        TabView(selection: $router.tab) {
            NavigationStack(path: $router.homePath) { HomeView().routes() }
                .tabItem { Label("Home", systemImage: "house.fill") }.tag(0)
            NavigationStack(path: $router.searchPath) { SearchView().routes() }
                .tabItem { Label("Search", systemImage: "magnifyingglass") }.tag(1)
            NavigationStack(path: $router.boxPath) { MyBoxView().routes() }
                .tabItem { Label("My Box", systemImage: "square.stack.fill") }.tag(2)
            NavigationStack { DownloadsView() }
                .tabItem { Label("Downloads", systemImage: "arrow.down.circle.fill") }.tag(3)
            NavigationStack { SettingsView() }
                .tabItem { Label("Settings", systemImage: "gearshape.fill") }.tag(4)
        }
    }
}

extension View {
    func routes() -> some View {
        navigationDestination(for: MetaRoute.self) { DetailView(route: $0) }
            .navigationDestination(for: AddonStore.CatalogRef.self) { CatalogGridView(ref: $0) }
    }
}

// MARK: - Home

@MainActor
final class HomeModel: ObservableObject {
    struct Row: Identifiable {
        var ref: AddonStore.CatalogRef
        var items: [MetaItem] = []
        var loading = true
        var failed = false
        var id: String { ref.id }
    }
    @Published var rows: [Row] = []
    private var loadedRevision = -1

    func load(_ store: AddonStore, force: Bool = false) {
        guard force || store.revision != loadedRevision || rows.isEmpty else { return }
        loadedRevision = store.revision
        rows = store.homeCatalogs.map { Row(ref: $0) }
        for r in rows {
            Task {
                let items = try? await AddonAPI.catalog(r.ref.addon, r.ref.catalog)
                if let i = rows.firstIndex(where: { $0.id == r.id }) {
                    rows[i].items = items ?? []
                    rows[i].loading = false
                    rows[i].failed = items == nil
                }
            }
        }
    }

    var billboard: MetaItem? { rows.first(where: { !$0.items.isEmpty })?.items.first { $0.background != nil } }
}

struct HomeView: View {
    @EnvironmentObject var addons: AddonStore
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var router: Router
    @StateObject private var model = HomeModel()

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 26) {
                if let b = model.billboard { Billboard(meta: b) }
                if let err = addons.loadError, addons.addons.isEmpty {
                    VStack(spacing: 12) {
                        Text(err).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Button("Try again") { Task { await addons.bootstrap() } }.buttonStyle(.borderedProminent)
                    }.frame(maxWidth: .infinity).padding(.top, 120)
                }
                let cw = library.continueWatching
                if !cw.isEmpty {
                    RowSection(title: "Continue Watching") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 12) { ForEach(cw) { ContinueCard(p: $0) } }.padding(.horizontal, 16)
                        }
                    }
                }
                if !library.myBox.isEmpty {
                    RowSection(title: "My Box") { PosterRow(items: library.myBox, addonBase: nil) }
                }
                ForEach(model.rows) { row in
                    if row.loading || !row.items.isEmpty {
                        RowSection(title: row.ref.title, more: row.items.count >= 10 ? row.ref : nil) {
                            if row.loading && row.items.isEmpty { PlaceholderRow() } else { PosterRow(items: row.items, addonBase: row.ref.addon.base) }
                        }
                    }
                }
                if addons.homeCatalogs.isEmpty && !addons.addons.isEmpty {
                    Text("Add an add-on with catalogs (for example Cinemeta) in Settings › Add-ons.")
                        .foregroundStyle(.secondary).padding()
                }
            }
            .padding(.bottom, 30)
        }
        .background(Theme.background)
        .ignoresSafeArea(edges: model.billboard == nil ? [] : .top)
        .navigationTitle("")
        .toolbar(.hidden, for: .navigationBar)
        .refreshable {
            await addons.refreshManifests()
            model.load(addons, force: true)
        }
        .onAppear { model.load(addons) }
        .onChange(of: addons.revision) { _ in model.load(addons) }
    }
}

struct RowSection<Content: View>: View {
    var title: String
    var more: AddonStore.CatalogRef? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.title3.bold())
                Spacer()
                if let m = more {
                    NavigationLink(value: m) { Text("View All").font(.subheadline.weight(.semibold)) }
                }
            }.padding(.horizontal, 16)
            content
        }
    }
}

struct PosterRow: View {
    var items: [MetaItem]
    var addonBase: String?
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 10) {
                ForEach(items) { m in
                    NavigationLink(value: MetaRoute(m, addonBase: addonBase)) { PosterCard(meta: m) }.buttonStyle(.plain)
                }
            }.padding(.horizontal, 16)
        }
    }
}

struct PlaceholderRow: View {
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) { ForEach(0..<6, id: \.self) { _ in RoundedRectangle(cornerRadius: 8).fill(Theme.card).frame(width: 112, height: 168) } }
                .padding(.horizontal, 16)
        }.disabled(true)
    }
}

struct PosterCard: View {
    var meta: MetaItem
    var width: CGFloat = 112
    @EnvironmentObject var library: LibraryStore

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            RemoteImage(url: meta.poster, maxPixel: 360)
                .frame(width: width, height: width * 1.5)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(alignment: .topTrailing) {
                    if library.inBox(meta.id) {
                        Image(systemName: "bookmark.fill").font(.caption).foregroundStyle(Theme.accent).padding(6)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if meta.poster == nil {
                        Text(meta.name).font(.caption.bold()).padding(6).lineLimit(3)
                    }
                }
            Text(meta.name).font(.caption).lineLimit(1).frame(width: width, alignment: .leading)
        }
        .contextMenu {
            Button { library.toggleBox(meta) } label: {
                Label(library.inBox(meta.id) ? "Remove from My Box" : "Add to My Box", systemImage: library.inBox(meta.id) ? "minus.circle" : "plus.circle")
            }
        }
    }
}

struct Billboard: View {
    var meta: MetaItem
    @EnvironmentObject var library: LibraryStore

    var body: some View {
        ZStack(alignment: .bottom) {
            BannerImage(url: meta.background ?? meta.poster, height: 470)
                .overlay(LinearGradient(colors: [.clear, .black.opacity(0.4), .black], startPoint: .center, endPoint: .bottom))
            VStack(spacing: 14) {
                if let logo = meta.logo {
                    RemoteImage(url: logo, maxPixel: 700, mode: .fit, plain: true).frame(maxWidth: 260, maxHeight: 90)
                } else {
                    Text(meta.name).font(.largeTitle.bold()).multilineTextAlignment(.center)
                }
                if let g = meta.genres, !g.isEmpty {
                    Text(g.prefix(3).joined(separator: " • ")).font(.footnote).foregroundStyle(.secondary)
                }
                HStack(spacing: 14) {
                    Button { library.toggleBox(meta) } label: {
                        Label(library.inBox(meta.id) ? "In My Box" : "My Box", systemImage: library.inBox(meta.id) ? "checkmark" : "plus")
                    }.buttonStyle(.bordered).tint(.white)
                    NavigationLink(value: MetaRoute(meta)) {
                        Label("Play", systemImage: "play.fill").frame(minWidth: 110)
                    }.buttonStyle(.borderedProminent).tint(.white).foregroundStyle(.black)
                }
            }.padding(.bottom, 18).padding(.horizontal)
        }
    }
}

struct ContinueCard: View {
    var p: WatchProgress
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var router: Router
    @State private var picking = false
    @State private var pendingStream: StreamItem?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomLeading) {
                RemoteImage(url: p.meta.background ?? p.meta.poster, maxPixel: 600)
                    .frame(width: 230, height: 130)
                Image(systemName: "play.circle.fill").font(.system(size: 38)).foregroundStyle(.white.opacity(0.9))
                    .frame(width: 230, height: 130)
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Rectangle().fill(.white.opacity(0.25))
                        Rectangle().fill(Theme.accent).frame(width: g.size.width * p.fraction)
                    }
                }.frame(height: 4)
            }
            .frame(width: 230, height: 130)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            Text(p.meta.name).font(.subheadline.weight(.semibold)).lineLimit(1)
            Text(p.season != nil ? "S\(p.season!) E\(p.episode ?? 0)\(p.episodeTitle.map { " · " + $0 } ?? "")" : remaining)
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(width: 230)
        .contentShape(Rectangle())
        .onTapGesture { resume() }
        .contextMenu {
            Button { picking = true } label: { Label("Choose Source", systemImage: "square.stack.3d.up") }
            Button { router.show(MetaRoute(p.meta)) } label: { Label("View Details", systemImage: "info.circle") }
            Button(role: .destructive) { library.removeFromContinue(metaId: p.meta.id) } label: { Label("Remove from Continue Watching", systemImage: "xmark") }
        }
        .sheet(isPresented: $picking, onDismiss: {
            if let s = pendingStream { pendingStream = nil; play(s, episodes: []) }
        }) {
            StreamPickerView(meta: p.meta, video: video, mode: .play) { s in
                pendingStream = s
                picking = false
            }
        }
    }

    private var remaining: String {
        let m = max(0, (p.duration - p.position) / 60000)
        return "\(m) min left"
    }
    private var video: Video? {
        p.season == nil ? nil : Video(id: p.videoId, title: p.episodeTitle, season: p.season, episode: p.episode)
    }

    private func resume() {
        if let s = p.stream { play(s, episodes: []) } else { picking = true }
    }

    private func play(_ s: StreamItem, episodes: [Video]) {
        // Episodes come with the full meta: fetch it so Up Next works, but don't wait long for it.
        let meta = p.meta
        let v = video
        Task {
            var eps: [Video] = []
            if v != nil, let a = AddonStore.shared.metaAddon(type: meta.type, id: meta.id), let full = try? await AddonAPI.meta(a, type: meta.type, id: meta.id) {
                eps = full.episodes
            }
            PlayerLauncher.play(PlaySession(meta: meta, video: v, stream: s, episodes: eps, localFile: nil))
        }
    }
}

// MARK: - Catalog grid ("View All")

struct CatalogGridView: View {
    var ref: AddonStore.CatalogRef
    @State private var items: [MetaItem] = []
    @State private var loading = false
    @State private var done = false
    @State private var genre: String?

    var body: some View {
        ScrollView {
            if !ref.catalog.genres.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        Chip(title: "All", on: genre == nil) { genre = nil; reload() }
                        ForEach(ref.catalog.genres, id: \.self) { g in Chip(title: g, on: genre == g) { genre = g; reload() } }
                    }.padding(.horizontal, 16)
                }.padding(.vertical, 6)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 10)], spacing: 14) {
                ForEach(items) { m in
                    NavigationLink(value: MetaRoute(m, addonBase: ref.addon.base)) { PosterCard(meta: m, width: 105) }.buttonStyle(.plain)
                        .onAppear { if m.id == items.last?.id { more() } }
                }
            }.padding(.horizontal, 16)
            if loading { ProgressView().padding() }
        }
        .navigationTitle(ref.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if items.isEmpty { more() } }
    }

    private func reload() { items = []; done = false; more() }

    private func more() {
        guard !loading, !done else { return }
        loading = true
        var extra: [(String, String)] = []
        if let g = genre { extra.append(("genre", g)) }
        if !items.isEmpty { extra.append(("skip", String(items.count))) }
        let skipOK = ref.catalog.supports("skip") || items.isEmpty
        Task {
            let got = skipOK ? ((try? await AddonAPI.catalog(ref.addon, ref.catalog, extra: extra)) ?? []) : []
            let have = Set(items.map { $0.id })
            let fresh = got.filter { !have.contains($0.id) }
            items += fresh
            done = fresh.isEmpty
            loading = false
        }
    }
}

struct Chip: View {
    var title: String
    var on: Bool
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(.subheadline.weight(.semibold)).padding(.horizontal, 14).padding(.vertical, 7)
                .background(Capsule().fill(on ? Theme.accent : Theme.card))
                .foregroundStyle(on ? Color.black : Color.white)
        }.buttonStyle(.plain)
    }
}

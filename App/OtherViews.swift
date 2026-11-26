import SwiftUI
import UIKit

// MARK: - Search

@MainActor
final class SearchModel: ObservableObject {
    @Published var results: [(AddonStore.CatalogRef, [MetaItem])] = []
    @Published var searching = false
    @Published var searched = ""
    private var task: Task<Void, Never>?

    func run(_ q: String) {
        let query = q.trimmingCharacters(in: .whitespaces)
        task?.cancel()
        guard query.count >= 2 else { results = []; searched = ""; return }
        searching = true
        let cats = AddonStore.shared.searchCatalogs
        task = Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            if Task.isCancelled { return }
            var out: [(AddonStore.CatalogRef, [MetaItem])] = []
            await withTaskGroup(of: (Int, [MetaItem]).self) { g in
                for (i, c) in cats.enumerated() {
                    g.addTask { (i, (try? await AddonAPI.catalog(c.addon, c.catalog, extra: [("search", query)])) ?? []) }
                }
                var got: [Int: [MetaItem]] = [:]
                for await (i, items) in g { got[i] = items }
                out = cats.indices.compactMap { i in (got[i] ?? []).isEmpty ? nil : (cats[i], got[i]!) }
            }
            if Task.isCancelled { return }
            results = out
            searched = query
            searching = false
        }
    }
}

struct SearchView: View {
    @EnvironmentObject var settings: AppSettings
    @StateObject private var model = SearchModel()
    @State private var query = ""

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                if query.isEmpty {
                    if !settings.recentSearches.isEmpty {
                        HStack {
                            Text("Recent Searches").font(.headline)
                            Spacer()
                            Button("Clear") { settings.recentSearches = [] }.font(.subheadline)
                        }.padding(.horizontal, 16)
                        ForEach(settings.recentSearches, id: \.self) { r in
                            Button { query = r; model.run(r) } label: {
                                Label(r, systemImage: "clock.arrow.circlepath").frame(maxWidth: .infinity, alignment: .leading)
                            }.padding(.horizontal, 16).foregroundStyle(.white)
                        }
                    }
                } else if model.searching && model.results.isEmpty {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 60)
                } else if model.results.isEmpty && !model.searched.isEmpty {
                    Text("No results found.").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.top, 60)
                }
                ForEach(model.results, id: \.0.id) { ref, items in
                    RowSection(title: ref.catalog.type == "movie" ? "Movies" : ref.catalog.type == "series" ? "TV Shows" : ref.title) {
                        PosterRow(items: items, addonBase: ref.addon.base)
                    }
                }
            }.padding(.vertical, 12)
        }
        .background(Theme.background)
        .navigationTitle("Search")
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search shows, movies...")
        .onChange(of: query) { q in model.run(q) }
        .onSubmit(of: .search) { settings.addRecent(query) }
    }
}

// MARK: - My Box

struct MyBoxView: View {
    @EnvironmentObject var library: LibraryStore
    @State private var filter = 0

    var body: some View {
        let items = library.myBox.filter { filter == 0 || (filter == 1 ? $0.type == "movie" : $0.type != "movie") }
        ScrollView {
            Picker("Filter My Box", selection: $filter) {
                Text("All").tag(0); Text("Movies").tag(1); Text("TV Shows").tag(2)
            }.pickerStyle(.segmented).padding(.horizontal, 16).padding(.top, 8)
            if items.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "square.stack").font(.system(size: 44)).foregroundStyle(.secondary)
                    Text("Your List is empty").font(.headline)
                    Text("Tap “My Box” on any title to keep it here.").font(.subheadline).foregroundStyle(.secondary)
                }.padding(.top, 100)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 10)], spacing: 14) {
                ForEach(items) { m in
                    NavigationLink(value: MetaRoute(m)) { PosterCard(meta: m, width: 105) }.buttonStyle(.plain)
                }
            }.padding(16)
        }
        .background(Theme.background)
        .navigationTitle("My Box")
    }
}

// MARK: - Downloads

struct DownloadsView: View {
    @EnvironmentObject var downloads: DownloadManager
    @State private var confirmDelete: DownloadItem?

    var body: some View {
        List {
            if downloads.items.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "arrow.down.circle").font(.system(size: 44)).foregroundStyle(.secondary)
                    Text("No Downloads Yet").font(.headline)
                    Text("Use Download on a movie, or hold an episode and pick Download.").font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }.frame(maxWidth: .infinity).padding(.vertical, 60).listRowBackground(Color.clear)
            }
            ForEach(downloads.items) { it in
                DownloadRow(item: it)
                    .swipeActions {
                        Button(role: .destructive) { confirmDelete = it } label: { Label("Delete", systemImage: "trash") }
                        if it.state == .failed { Button { downloads.retry(it.id) } label: { Label("Retry", systemImage: "arrow.clockwise") }.tint(.blue) }
                    }
                    .contextMenu {
                        if it.state == .failed { Button { downloads.retry(it.id) } label: { Label("Try again", systemImage: "arrow.clockwise") } }
                        Button(role: .destructive) { confirmDelete = it } label: { Label("Delete Download", systemImage: "trash") }
                    }
            }
            if downloads.items.contains(where: { $0.stream.isTorrent && $0.state == .downloading }) {
                Text("Torrent downloads continue only while MyBox is open.").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Downloads")
        .confirmationDialog("Delete this download?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }), titleVisibility: .visible) {
            Button("Delete Download", role: .destructive) { if let d = confirmDelete { downloads.delete(d.id) }; confirmDelete = nil }
        } message: { Text(confirmDelete.map { "\($0.title) \($0.subtitle)" } ?? "") }
    }
}

struct DownloadRow: View {
    var item: DownloadItem

    var body: some View {
        HStack(spacing: 12) {
            RemoteImage(url: item.meta.poster, maxPixel: 200).frame(width: 52, height: 78).clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                if !item.subtitle.isEmpty { Text(item.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                switch item.state {
                case .done:
                    Text("Downloaded · \(formatBytes(item.total))").font(.caption).foregroundStyle(Theme.accent)
                case .failed:
                    Text(item.error ?? "Download failed").font(.caption).foregroundStyle(.red).lineLimit(2)
                case .queued, .downloading:
                    ProgressView(value: item.fraction).tint(Theme.accent)
                    Text(item.total > 0 ? "\(formatBytes(item.received)) of \(formatBytes(item.total))" : "Preparing…")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if item.state == .done { Image(systemName: "play.circle.fill").font(.title).foregroundStyle(.white) }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard item.state == .done, let f = item.fileURL else { return }
            PlayerLauncher.play(PlaySession(meta: item.meta, video: item.video, stream: item.stream, episodes: [], localFile: f))
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var addons: AddonStore
    @EnvironmentObject var router: Router
    @EnvironmentObject var downloads: DownloadManager
    @State private var cacheSize: Int64 = 0
    @State private var dlSize: Int64 = 0
    @State private var showAddons = false

    var body: some View {
        Form {
            SwiftUI.Section {
                NavigationLink { AddonsView() } label: {
                    Label("My Add-ons", systemImage: "puzzlepiece.extension.fill")
                        .badge(addons.addons.count)
                }
            }
            SwiftUI.Section("Playback") {
                Toggle("Autoplay next episode", isOn: $settings.autoplayNext)
                Stepper("Skip Intro jumps \(settings.skipIntroSeconds) s", value: $settings.skipIntroSeconds, in: 30...180, step: 5)
                Picker("Buffer", selection: $settings.bufferMs) {
                    Text("Low (1.5 s)").tag(1500); Text("Normal (3 s)").tag(3000); Text("High (6 s)").tag(6000); Text("Very high (12 s)").tag(12000)
                }
            }
            SwiftUI.Section {
                Picker("Language", selection: $settings.subtitleLanguage) {
                    Text("Off").tag("")
                    ForEach(Languages.common.filter { $0.0 != "zho" }, id: \.0) { code, name in Text(name).tag(code) }
                }
                Picker("Text size", selection: $settings.subtitleSize) {
                    Text("Small").tag(0); Text("Medium").tag(1); Text("Large").tag(2)
                }
            } header: { Text("Subtitles") } footer: { Text("Subtitles in this language turn on by themselves when a video starts.") }
            SwiftUI.Section("Storage") {
                HStack { Text("Downloads"); Spacer(); Text(formatBytes(dlSize)).foregroundStyle(.secondary) }
                HStack { Text("Torrent cache"); Spacer(); Text(formatBytes(cacheSize)).foregroundStyle(.secondary) }
                Button("Clear torrent cache") {
                    TorrentEngine.cleanCache(keep: downloads.activeTorrentHashes)
                    cacheSize = TorrentEngine.cacheSize()
                }
            }
            SwiftUI.Section("About") {
                HStack { Text("Version"); Spacer(); Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "").foregroundStyle(.secondary) }
                Text("MyBox plays what your add-ons find. It has no catalog or sources of its own.").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Settings")
        .navigationDestination(isPresented: $showAddons) { AddonsView() }
        .onAppear {
            cacheSize = TorrentEngine.cacheSize()
            dlSize = downloads.totalSize()
            if router.installPrompt != nil { showAddons = true }
        }
        .onChange(of: router.installPrompt) { v in if v != nil { showAddons = true } }
    }
}

struct AddonsView: View {
    @EnvironmentObject var addons: AddonStore
    @EnvironmentObject var router: Router
    @State private var adding = false
    @State private var link = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        List {
            SwiftUI.Section {
                ForEach(addons.addons) { a in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            if let l = a.manifest.logo { RemoteImage(url: l, maxPixel: 100, mode: .fit, plain: true).frame(width: 28, height: 28) }
                            Text(a.name).font(.headline)
                            if let v = a.manifest.version { Text("v\(v)").font(.caption).foregroundStyle(.secondary) }
                        }
                        if let d = a.manifest.description { Text(d).font(.caption).foregroundStyle(.secondary).lineLimit(3) }
                        Text(resourcesText(a)).font(.caption2).foregroundStyle(Theme.accent)
                        if a.manifest.configurationRequired { Text("This add-on needs setting up on its website first.").font(.caption2).foregroundStyle(.red) }
                    }.padding(.vertical, 2)
                }
                .onDelete { idx in idx.map { addons.addons[$0] }.forEach(addons.remove) }
                .onMove { addons.move(from: $0, to: $1) }
            } footer: {
                Text("Add any add-on with its manifest link (…/manifest.json or stremio://…). Sources are asked for in this order.")
            }
            if busy { HStack { ProgressView(); Text("Adding…") } }
        }
        .navigationTitle("My Add-ons")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) { EditButton() }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { link = UIPasteboard.general.string?.contains("manifest") == true ? UIPasteboard.general.string! : ""; adding = true } label: { Image(systemName: "plus") }
            }
        }
        .alert("Add any add-on", isPresented: $adding) {
            TextField("https://…/manifest.json", text: $link).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Add") { install(link) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Paste the add-on's manifest link.") }
        .alert(error ?? "", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) { Button("OK", role: .cancel) {} }
        .onAppear {
            if let p = router.installPrompt { router.installPrompt = nil; install(p) }
        }
    }

    private func resourcesText(_ a: Addon) -> String {
        var r = a.manifest.resources.map { $0.name.capitalized }
        if !a.manifest.catalogs.isEmpty && !r.contains("Catalog") { r.insert("Catalog", at: 0) }
        return r.joined(separator: " · ")
    }

    private func install(_ s: String) {
        busy = true
        Task {
            do { _ = try await addons.install(s) } catch { self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
            busy = false
        }
    }
}

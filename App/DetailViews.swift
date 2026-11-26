import SwiftUI

@MainActor
final class DetailModel: ObservableObject {
    @Published var meta: MetaItem
    @Published var loading = true
    @Published var failed = false
    @Published var season: Int?

    init(_ preview: MetaItem) { meta = preview }

    func load(addonBase: String?) async {
        guard let a = AddonStore.shared.metaAddon(type: meta.type, id: meta.id, prefer: addonBase) else {
            loading = false
            return
        }
        do {
            if let m = try await AddonAPI.meta(a, type: meta.type, id: meta.id) {
                var full = m
                if full.poster == nil { full.poster = meta.poster }
                if full.background == nil { full.background = meta.background }
                meta = full
            }
        } catch { failed = true }
        loading = false
        if season == nil { season = pickSeason() }
    }

    /// The season of the episode to continue, else the first real one.
    private func pickSeason() -> Int? {
        let seasons = meta.seasons
        guard !seasons.isEmpty else { return nil }
        if let p = LibraryStore.shared.continueWatching.first(where: { $0.meta.id == meta.id }), let s = p.season { return s }
        return seasons.first { $0 != 0 } ?? seasons.first
    }

    var isSeries: Bool { meta.type == "series" || !(meta.videos ?? []).isEmpty && meta.type != "movie" }

    /// The episode Play should start: the one in progress, else the first unwatched released one.
    func episodeToPlay(_ lib: LibraryStore) -> Video? {
        let eps = meta.episodes.filter { ($0.season ?? 0) != 0 }
        let list = eps.isEmpty ? meta.episodes : eps
        if let p = lib.continueWatching.first(where: { $0.meta.id == meta.id }), let v = list.first(where: { $0.id == p.videoId }) {
            if !p.finished { return v }
        }
        let now = Date()
        return list.first { !lib.watched.contains($0.id) && ($0.releasedDate.map { $0 <= now } ?? true) } ?? list.first
    }
}

struct DetailView: View {
    var route: MetaRoute
    @StateObject private var model: DetailModel
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var downloads: DownloadManager
    @EnvironmentObject var router: Router
    @State private var picker: PickerJob?
    @State private var message: String?
    @State private var pendingPlay: PlaySession?
    @State private var pendingDownload: PendingDownload?

    struct PendingDownload { var video: Video?; var stream: StreamItem }
    @Environment(\.openURL) private var openURL

    struct PickerJob: Identifiable {
        var video: Video?
        var mode: StreamPickerView.Mode
        var id: String { (video?.id ?? "movie") + "\(mode)" }
    }

    init(route: MetaRoute) {
        self.route = route
        _model = StateObject(wrappedValue: DetailModel(route.preview))
    }

    var body: some View {
        let m = model.meta
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header(m)
                VStack(alignment: .leading, spacing: 14) {
                    infoLine(m)
                    buttons(m)
                    if let d = m.description { Text(d).font(.subheadline).foregroundStyle(.white.opacity(0.85)) }
                    credits(m)
                    if model.isSeries { episodes(m) }
                    if model.loading { ProgressView().frame(maxWidth: .infinity).padding() }
                    if model.failed { Text("Something went wrong. Please try again.").foregroundStyle(.secondary) }
                }.padding(.horizontal, 16)
            }.padding(.bottom, 40)
        }
        .background(Theme.background)
        .ignoresSafeArea(edges: .top)
        .navigationBarTitleDisplayMode(.inline)
        .task { if model.loading { await model.load(addonBase: route.addonBase) } }
        .sheet(item: $picker, onDismiss: afterPicker) { job in
            StreamPickerView(meta: model.meta, video: job.video, mode: job.mode) { s in
                // Act once the sheet is gone: a player shown on a closing sheet closes with it.
                if job.mode == .download {
                    pendingDownload = PendingDownload(video: job.video, stream: s)
                } else {
                    pendingPlay = PlaySession(meta: model.meta, video: job.video, stream: s, episodes: model.meta.episodes, localFile: nil)
                }
                picker = nil
            }
        }
        .onChange(of: router.diagPlay) { want in
            if want != nil && !model.loading { playTapped() }
        }
        .onChange(of: model.loading) { loading in
            if !loading && router.diagPlay != nil { playTapped() }
        }
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        }
    }

    private func afterPicker() {
        if let p = pendingPlay {
            pendingPlay = nil
            PlayerLauncher.play(p)
        }
        if let d = pendingDownload {
            pendingDownload = nil
            message = downloads.enqueue(meta: model.meta, video: d.video, stream: d.stream) ?? "Added to Downloads."
        }
    }

    /// The Play button: the downloaded copy if there is one, else the sources sheet.
    private func playTapped() {
        let m = model.meta
        let ep = model.isSeries ? model.episodeToPlay(library) : nil
        if model.isSeries && ep == nil { return }
        let offline = downloads.item(for: ep?.id ?? m.id).flatMap { $0.state == .done ? $0 : nil }
        if let o = offline, let f = o.fileURL {
            PlayerLauncher.play(PlaySession(meta: m, video: ep, stream: o.stream, episodes: m.episodes, localFile: f))
        } else {
            picker = PickerJob(video: ep, mode: .play)
        }
    }

    private func header(_ m: MetaItem) -> some View {
        ZStack(alignment: .bottomLeading) {
            BannerImage(url: m.background ?? m.poster, height: 300)
                .overlay(LinearGradient(colors: [.black.opacity(0.3), .clear, .black], startPoint: .top, endPoint: .bottom))
            HStack(alignment: .bottom, spacing: 14) {
                RemoteImage(url: m.poster, maxPixel: 360).frame(width: 96, height: 144).clipShape(RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 6) {
                    if let logo = m.logo {
                        RemoteImage(url: logo, maxPixel: 600, mode: .fit, plain: true).frame(maxWidth: 220, maxHeight: 70, alignment: .leading)
                    } else {
                        Text(m.name).font(.title.bold()).lineLimit(3)
                    }
                }
            }.padding(16)
        }
    }

    private func infoLine(_ m: MetaItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if m.logo != nil { Text(m.name).font(.title3.bold()) }
            HStack(spacing: 10) {
                if let y = m.releaseInfo { Text(y) }
                if let r = m.runtime { Text(r) }
                if let i = m.imdbRating, !i.isEmpty { Label(i, systemImage: "star.fill").labelStyle(.titleAndIcon).foregroundStyle(.yellow) }
                if model.isSeries { Text("\(m.seasons.filter { $0 != 0 }.count) Seasons") }
            }.font(.subheadline).foregroundStyle(.secondary)
            if let g = m.genres, !g.isEmpty { Text(g.joined(separator: " • ")).font(.footnote).foregroundStyle(.secondary) }
            if let a = m.awards, !a.isEmpty { Label(a, systemImage: "trophy.fill").font(.footnote).foregroundStyle(Theme.accent) }
        }
    }

    private func buttons(_ m: MetaItem) -> some View {
        let ep = model.isSeries ? model.episodeToPlay(library) : nil
        let resumeId = ep?.id ?? m.id
        let resuming = library.resumePosition(resumeId) != nil
        let playTitle: String = {
            if let e = ep { return (resuming ? "Resume " : "Play ") + e.code }
            return resuming ? "Resume" : "Play"
        }()
        let offline = downloads.item(for: resumeId).flatMap { $0.state == .done ? $0 : nil }
        return VStack(spacing: 10) {
            Button { playTapped() } label: {
                Label(offline != nil ? playTitle + " (Offline)" : playTitle, systemImage: "play.fill").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent).tint(.white).foregroundStyle(.black)
            .disabled(model.isSeries && ep == nil)
            HStack(spacing: 10) {
                Button { library.toggleBox(m) } label: {
                    Label(library.inBox(m.id) ? "In My Box" : "My Box", systemImage: library.inBox(m.id) ? "checkmark" : "plus").frame(maxWidth: .infinity)
                }
                if let t = m.trailers?.first(where: { ($0.type ?? "Trailer") == "Trailer" }) ?? m.trailers?.first,
                   let u = URL(string: "https://www.youtube.com/watch?v=\(t.source)") {
                    Button { openURL(u) } label: { Label("Trailer", systemImage: "film").frame(maxWidth: .infinity) }
                }
                if !model.isSeries {
                    Button { picker = PickerJob(video: nil, mode: .download) } label: {
                        Label("Download", systemImage: "arrow.down.circle").frame(maxWidth: .infinity)
                    }
                }
            }.buttonStyle(.bordered).tint(.white).lineLimit(1).minimumScaleFactor(0.8)
        }
    }

    @ViewBuilder
    private func credits(_ m: MetaItem) -> some View {
        if let c = m.cast, !c.isEmpty {
            Text("Cast: ").font(.footnote.bold()) + Text(c.prefix(8).joined(separator: ", ")).font(.footnote).foregroundColor(.secondary)
        }
        if let d = m.director, !d.isEmpty {
            Text("Director: ").font(.footnote.bold()) + Text(d.joined(separator: ", ")).font(.footnote).foregroundColor(.secondary)
        }
    }

    @ViewBuilder
    private func episodes(_ m: MetaItem) -> some View {
        let seasons = m.seasons
        if !seasons.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(seasons, id: \.self) { s in
                        Chip(title: s == 0 ? "Specials" : "Season \(s)", on: model.season == s) { model.season = s }
                    }
                }
            }.padding(.top, 8)
            let eps = m.episodes.filter { $0.season == model.season }
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(eps) { v in
                    EpisodeRow(video: v, meta: m) { mode in picker = PickerJob(video: v, mode: mode) }
                }
            }
        }
    }
}

struct EpisodeRow: View {
    var video: Video
    var meta: MetaItem
    var pick: (StreamPickerView.Mode) -> Void
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var downloads: DownloadManager

    var body: some View {
        let p = library.progress[video.id]
        let watched = library.watched.contains(video.id)
        let future = video.releasedDate.map { $0 > Date() } ?? false
        let dl = downloads.item(for: video.id)
        HStack(alignment: .top, spacing: 12) {
            ZStack(alignment: .bottomLeading) {
                RemoteImage(url: video.thumbnail ?? meta.background, maxPixel: 400).frame(width: 140, height: 79)
                if let p = p, !watched {
                    GeometryReader { g in
                        Rectangle().fill(Theme.accent).frame(width: g.size.width * p.fraction, height: 3)
                    }.frame(height: 3)
                }
            }
            .frame(width: 140, height: 79)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay { if watched { Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(Theme.accent) } }
            VStack(alignment: .leading, spacing: 3) {
                Text("\(video.episode ?? 0). \(video.displayTitle)").font(.subheadline.weight(.semibold)).lineLimit(2)
                if let d = video.releasedDate {
                    Text(future ? "Coming " + d.formatted(date: .abbreviated, time: .omitted) : d.formatted(date: .abbreviated, time: .omitted))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let o = video.overview { Text(o).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                if let dl = dl {
                    Label(dl.state == .done ? "Available Offline" : "Downloading \(Int(dl.fraction * 100))%", systemImage: "arrow.down.circle.fill")
                        .font(.caption2).foregroundStyle(Theme.accent)
                }
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .opacity(future ? 0.5 : 1)
        .onTapGesture {
            if let d = dl, d.state == .done, let f = d.fileURL {
                PlayerLauncher.play(PlaySession(meta: meta, video: video, stream: d.stream, episodes: meta.episodes, localFile: f))
            } else { pick(.play) }
        }
        .contextMenu {
            Button { pick(.play) } label: { Label("Play", systemImage: "play.fill") }
            Button { pick(.download) } label: { Label("Download", systemImage: "arrow.down.circle") }
            if watched {
                Button { library.setWatched(video.id, false) } label: { Label("Mark as Unwatched", systemImage: "eye.slash") }
            } else {
                Button { library.setWatched(video.id, true) } label: { Label("Mark as Watched", systemImage: "eye") }
            }
        }
    }
}

// MARK: - Sources

@MainActor
final class StreamModel: ObservableObject {
    struct Group: Identifiable {
        var addon: Addon
        var streams: [StreamItem] = []
        var loading = true
        var error: String?
        var id: String { addon.id }
    }
    @Published var groups: [Group] = []
    private var started = false

    func load(type: String, id: String) {
        guard !started else { return }
        started = true
        groups = AddonStore.shared.streamAddons(type: type, id: id).map { Group(addon: $0) }
        for g in groups {
            Task {
                var err: String?
                let list: [StreamItem]
                do { list = try await AddonAPI.streams(g.addon, type: type, id: id) } catch {
                    list = []
                    err = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
                if Diag.enabled {
                    let urls = list.filter { $0.url != nil }.count, torrents = list.filter { $0.isTorrent }.count
                    Diag.log("streams \(g.addon.name) \(type) \(id): \(list.count) (links \(urls), torrents \(torrents)) error=\(err ?? "-")")
                    for (n, s) in list.prefix(4).enumerated() {
                        let where_ = s.url.flatMap { URL.lenient($0)?.host } ?? (s.isTorrent ? "torrent" : "-")
                        Diag.log("  #\(n) \(s.text.replacingOccurrences(of: "\n", with: " ").prefix(110)) \(where_)")
                    }
                }
                if let i = groups.firstIndex(where: { $0.id == g.id }) {
                    groups[i].streams = list.filter { $0.isPlayable || $0.externalUrl != nil }
                    groups[i].loading = false
                    groups[i].error = err
                }
            }
        }
    }
    var loading: Bool { groups.contains { $0.loading } }
}

struct StreamPickerView: View {
    enum Mode: Hashable { case play, download }
    var meta: MetaItem
    var video: Video?
    var mode: Mode
    var onPick: (StreamItem) -> Void
    @StateObject private var model = StreamModel()
    @State private var quality = 0
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if model.groups.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("No stream add-ons installed").font(.headline)
                        Text("Add any add-on that provides streams in Settings › Add-ons (paste its manifest link).")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }.padding(.vertical, 8)
                }
                ForEach(model.groups) { g in
                    let shown = g.streams.filter { quality == 0 || $0.quality == quality }
                    SwiftUI.Section {
                        if g.loading {
                            HStack { ProgressView(); Text("Finding sources…").foregroundStyle(.secondary) }
                        } else if let e = g.error {
                            Text(e).font(.footnote).foregroundStyle(.secondary)
                        } else if shown.isEmpty {
                            Text(g.streams.isEmpty ? "Your add-ons found no videos." : "None in this quality.").font(.footnote).foregroundStyle(.secondary)
                        }
                        ForEach(shown) { s in
                            Button { onPick(s) } label: { StreamRow(stream: s, mode: mode) }
                                .disabled(mode == .download && !s.isPlayable)
                        }
                    } header: { Text(g.addon.name) }
                }
                if !model.loading && !model.groups.isEmpty && model.groups.allSatisfy({ $0.streams.isEmpty }) {
                    Text("Nothing playable was found for this title.").foregroundStyle(.secondary)
                }
            }
            .listStyle(.insetGrouped)
            .safeAreaInset(edge: .top) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach([(0, "All"), (2160, "4K"), (1080, "1080p"), (720, "720p"), (480, "SD")], id: \.0) { q, t in
                            Chip(title: t, on: quality == q) { quality = q }
                        }
                    }.padding(.horizontal, 16).padding(.vertical, 6)
                }.background(.bar)
            }
            .navigationTitle(mode == .download ? "Choose quality to download" : "Choose Source")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(mode == .download ? "Download" : "Choose Source").font(.headline)
                        Text([meta.name, video?.code].compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .onAppear { model.load(type: meta.type, id: video?.id ?? meta.id) }
        .onReceive(model.$groups) { groups in
            // Test hook: pick a source the way a tap does (see Diag "detailplay").
            guard mode == .play, let want = Router.shared.diagPlay, !groups.isEmpty, !groups.contains(where: { $0.loading }) else { return }
            Router.shared.diagPlay = nil
            let all = groups.flatMap { $0.streams }.filter { $0.isPlayable && (want.quality == 0 || $0.quality == want.quality) }
            guard want.index < all.count else { Diag.log("autoplay: only \(all.count) sources"); return }
            let s = all[want.index]
            Diag.log("autoplay picks \(s.addonName): \(s.text.replacingOccurrences(of: "\n", with: " ").prefix(100))")
            DispatchQueue.main.async { onPick(s) }
        }
        .withStores()
    }
}

struct StreamRow: View {
    var stream: StreamItem
    var mode: StreamPickerView.Mode

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 4) {
                Image(systemName: stream.isTorrent ? "point.3.connected.trianglepath.dotted" : stream.url != nil ? "play.rectangle.fill" : "safari")
                    .font(.title3).foregroundStyle(Theme.accent)
                if !stream.qualityLabel.isEmpty {
                    Text(stream.qualityLabel).font(.caption2.bold()).padding(.horizontal, 4).padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 3).stroke(.white.opacity(0.6)))
                }
            }.frame(width: 44)
            VStack(alignment: .leading, spacing: 3) {
                if let n = stream.name { Text(n).font(.subheadline.weight(.semibold)).foregroundStyle(.white) }
                if let t = stream.title { Text(t).font(.caption).foregroundStyle(.secondary).lineLimit(6) }
            }
            Spacer(minLength: 0)
            Image(systemName: mode == .download ? "arrow.down.circle" : "play.circle").foregroundStyle(.secondary)
        }.padding(.vertical, 2)
    }
}

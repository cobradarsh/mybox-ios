import UIKit
import SwiftUI
import AVFoundation
import MobileVLCKit

struct PlaySession {
    var meta: MetaItem
    var video: Video?
    var stream: StreamItem
    var episodes: [Video]
    var localFile: URL?
    var videoId: String { video?.id ?? meta.id }
}

enum PlayerLauncher {
    @MainActor
    static func play(_ s: PlaySession) {
        if let ext = s.stream.externalUrl, s.stream.url == nil, s.stream.infoHash == nil, let u = URL.lenient(ext) {
            UIApplication.shared.open(u)
            return
        }
        present(PlayerViewController(session: s), attempt: 0)
    }

    /// Presents once no screen is opening or closing. A sheet that is closing takes anything shown on it along,
    /// which is how tapping a source used to end with no player at all.
    @MainActor
    private static func present(_ vc: PlayerViewController, attempt: Int) {
        guard let top = UIApplication.topViewController() else { return }
        let busy = top.isBeingDismissed || top.isBeingPresented || top.transitionCoordinator != nil
        if (busy || attempt == 0) && attempt < 40 {
            // The first look always waits a moment: SwiftUI starts closing a sheet only after the tap returns.
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 150_000_000)
                present(vc, attempt: attempt + 1)
            }
            return
        }
        Diag.log("present player on \(type(of: top)) after \(attempt) checks")
        vc.modalPresentationStyle = .fullScreen
        // The app must allow landscape before a landscape-only screen is presented, or UIKit throws.
        AppDelegate.orientationMask = .landscape
        top.present(vc, animated: true)
    }
}

extension UIApplication {
    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap { $0.windows }.first { $0.isKeyWindow } ?? scenes.first?.windows.first
        var top = window?.rootViewController
        while let p = top?.presentedViewController { top = p }
        return top
    }
}

private struct Chapter { var name: String; var start: Int; var end: Int }

final class PlayerViewController: UIViewController {
    private(set) var session: PlaySession
    private var player: VLCMediaPlayer!
    private let videoView = UIView()
    /// VLC hangs a tap recognizer of its own (for DVD menus) on the superview of the view it draws into. On our own
    /// view it answered every single tap before ours could, so tapping the video never brought the controls back.
    /// This host is that superview, and it takes no touches, so VLC's recognizer never sees one.
    private let videoHost = UIView()

    // controls
    private let controls = UIView()
    private let topShade = GradientView(top: true)
    private let bottomShade = GradientView(top: false)
    private let closeButton = UIButton(type: .system)
    private let titleLabel = UILabel()
    private let subLabel = UILabel()
    private let playButton = UIButton(type: .system)
    private let backButton = UIButton(type: .system)
    private let fwdButton = UIButton(type: .system)
    private let slider = UISlider()
    private let timeLabel = UILabel()
    private let durLabel = UILabel()
    private let tracksButton = UIButton(type: .system)
    private let speedButton = UIButton(type: .system)
    private let aspectButton = UIButton(type: .system)
    private let sourcesButton = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)

    // overlays
    private let spinner = UIActivityIndicatorView(style: .large)
    private let statusLabel = UILabel()
    private let skipButton = UIButton(type: .system)
    private let upNext = UpNextView()
    private let errorView = ErrorCardView()

    private var tick: Timer?
    private var hideWork: DispatchWorkItem?
    private var dragging = false
    private var startedPlaying = false
    private var wantPlaying = true
    private var lastTime: Int32 = -1
    private var stuckSince: Date?
    private var mediaReadyAt: Date?
    private var lastSave = Date.distantPast
    private var torrentHash: String?
    private var torrentFile: Int?
    private var lastStats = Date.distantPast
    private var torrentStatus = ""
    private var loadTask: Task<Void, Never>?
    private var subtitles: [SubtitleItem] = []
    private var subtitlesLoaded = false
    private var autoSubtitleDone = false
    private var chapters: [Chapter] = []
    private var chaptersRead = false
    private var introSkipped = false
    private var nextVideo: Video?
    private var nextStream: StreamItem?
    private var nextLoading = false
    private var upNextDismissed = false
    private var countdown: Int?
    private var countdownTimer: Timer?
    private var fillMode = false
    private var rate: Float = 1

    init(session: PlaySession) {
        self.session = session
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .landscapeRight }
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        buildUI()
        makePlayer()
        start()
        tick = Timer.scheduledTimer(timeInterval: 0.5, target: WeakTarget(self), selector: #selector(WeakTarget.fire), userInfo: nil, repeats: true)
        Diag.player = self
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        AppDelegate.orientationMask = .landscape
        rotate(to: .landscape)
        UIApplication.shared.isIdleTimerDisabled = true
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        rotate(to: .landscape)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        UIApplication.shared.isIdleTimerDisabled = false
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Taken away by something else (not the close button): stop the video and give portrait back.
        guard !closed, presentedViewController == nil else { return }
        Diag.log("player removed without close")
        shutdown()
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        UIApplication.topViewController()?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene?.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
    }

    private func rotate(to mask: UIInterfaceOrientationMask) {
        setNeedsUpdateOfSupportedInterfaceOrientations()
        view.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
    }

    private func makePlayer() {
        let sizes = ["20", "16", "12"]
        let size = sizes[max(0, min(2, AppSettings.shared.subtitleSize))]
        player = VLCMediaPlayer(options: ["--freetype-rel-fontsize=\(size)", "--freetype-outline-thickness=4", "--freetype-shadow-opacity=160"])
        player.drawable = videoView
    }

    // MARK: Loading

    private func start() {
        startedPlaying = false
        wantPlaying = true
        lastTime = -1
        stuckSince = nil
        mediaReadyAt = nil
        subtitles = session.stream.subtitles ?? []
        subtitlesLoaded = false
        autoSubtitleDone = false
        chapters = []
        chaptersRead = false
        introSkipped = false
        upNextDismissed = false
        nextStream = nil
        nextLoading = false
        stopCountdown()
        upNext.isHidden = true
        errorView.isHidden = true
        skipButton.isHidden = true
        torrentStatus = ""
        titleLabel.text = session.meta.name
        subLabel.text = session.video.map { [$0.code, $0.title].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ") } ?? session.stream.addonName
        nextVideo = Self.next(after: session.video, in: session.episodes)
        nextButton.isHidden = nextVideo == nil
        showSpinner(true, text: session.stream.isTorrent && session.localFile == nil ? "Fetching torrent metadata" : "Loading video")
        loadTask?.cancel()
        loadTask = Task { [weak self] in await self?.resolveAndPlay() }
        loadSubtitles()
    }

    /// Asks the source for its first bytes once, following redirects (Torrentio's debrid links resolve to the debrid
    /// server, which can take several seconds). VLC then gets the final address; an HTTP error or a web page in place
    /// of a video becomes a clear message instead of a silent failure. On a network error VLC still gets to try.
    static func probe(_ url: URL, headers: [String: String]) async -> (URL, String?) {
        var req = URLRequest(url: url, timeoutInterval: 45)
        req.setValue("bytes=0-1", forHTTPHeaderField: "Range")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let t0 = Date()
        do {
            let (bytes, resp) = try await URLSession.shared.bytes(for: req)
            bytes.task.cancel()
            guard let h = resp as? HTTPURLResponse else { return (url, nil) }
            let mime = h.mimeType?.lowercased() ?? ""
            Diag.log("probe \(h.statusCode) \(h.url?.host ?? "-") \(mime) \(h.expectedContentLength) in \(String(format: "%.1f", Date().timeIntervalSince(t0)))s")
            switch h.statusCode {
            case 401, 403: return (url, "The source refused the request (error \(h.statusCode)). If it's a debrid link, check the key or account in the add-on's settings.")
            case 404, 410: return (url, "This source isn't available any more (error \(h.statusCode)). Try another source.")
            case 400..<600: return (url, "The source answered with error \(h.statusCode). Try another source.")
            default: break
            }
            if mime.hasPrefix("text/html") { return (url, "The source sent a web page instead of a video. Try another source.") }
            return (h.url ?? url, nil)
        } catch {
            Diag.log("probe failed after \(String(format: "%.1f", Date().timeIntervalSince(t0)))s: \(error.localizedDescription)")
            return (url, nil)
        }
    }

    static func next(after v: Video?, in eps: [Video]) -> Video? {
        guard let v = v, let i = eps.firstIndex(where: { $0.id == v.id }), i + 1 < eps.count else { return nil }
        let n = eps[i + 1]
        if (v.season ?? 0) != 0 && (n.season ?? 0) == 0 { return nil }   // don't roll into specials
        if let d = n.releasedDate, d > Date() { return nil }
        return n
    }

    @MainActor
    private func resolveAndPlay() async {
        let s = session.stream
        var url: URL?
        if let f = session.localFile {
            url = f
        } else if let u = s.url {
            guard let raw = URL.lenient(u) else { showError("Invalid stream URL"); return }
            showSpinner(true, text: "Preparing stream")
            let (resolved, problem) = await Self.probe(raw, headers: s.behaviorHints?.requestHeaders ?? [:])
            if Task.isCancelled { return }
            if let p = problem { showError(p); return }
            url = resolved
        } else if let ih = s.infoHash {
            do {
                let info = try await TorrentEngine.shared.add(infoHash: ih, trackers: s.trackers, wait: 60)
                if Task.isCancelled { return }
                guard let f = TorrentEngine.pickFile(info, stream: s) else {
                    showError("Nothing playable was found in this torrent.")
                    return
                }
                torrentHash = ih
                torrentFile = f.i
                url = TorrentEngine.shared.streamURL(ih, file: f)
                showSpinner(true, text: "Connecting to peers")
            } catch {
                if Task.isCancelled { return }
                showError((error as? LocalizedError)?.errorDescription ?? "Torrent peers did not send data in time.")
                return
            }
        }
        guard let url = url else { showError("Invalid stream URL"); return }
        Diag.log("play \(url.scheme ?? "")://\(url.host ?? "")")   // host only: a debrid file link is a credential of sorts
        let media = VLCMedia(url: url)
        media.addOption(":network-caching=\(AppSettings.shared.bufferMs)")
        if let ms = LibraryStore.shared.resumePosition(session.videoId) {
            media.addOption(":start-time=\(Double(ms) / 1000)")
        }
        if let h = s.behaviorHints?.requestHeaders, session.localFile == nil {
            for (k, v) in h {
                switch k.lowercased() {
                case "user-agent": media.addOption(":http-user-agent=\(v)")
                case "referer", "referrer": media.addOption(":http-referrer=\(v)")
                default: break
                }
            }
        }
        player.media = media
        player.play()
        if rate != 1 { player.rate = rate }
        mediaReadyAt = Date()
    }

    private func loadSubtitles() {
        let s = session
        let addons = AddonStore.shared.subtitleAddons(type: s.meta.type, id: s.videoId)
        guard !addons.isEmpty else { subtitlesLoaded = true; return }
        Task { [weak self] in
            var all: [SubtitleItem] = []
            await withTaskGroup(of: [SubtitleItem].self) { g in
                for a in addons { g.addTask { (try? await AddonAPI.subtitles(a, type: s.meta.type, id: s.videoId)) ?? [] } }
                for await r in g { all += r }
            }
            await MainActor.run {
                guard let self = self, self.session.videoId == s.videoId else { return }
                let have = Set(self.subtitles.map { $0.url })
                self.subtitles += all.filter { !have.contains($0.url) }
                self.subtitlesLoaded = true
            }
        }
    }

    private func autoSubtitle() {
        guard !autoSubtitleDone, subtitlesLoaded, startedPlaying else { return }
        autoSubtitleDone = true
        let lang = AppSettings.shared.subtitleLanguage
        guard !lang.isEmpty else { return }
        // An embedded track in the right language wins over a downloaded one.
        let names = (player.videoSubTitlesNames as? [String]) ?? []
        let idx = (player.videoSubTitlesIndexes as? [NSNumber]) ?? []
        let langName = Languages.name(lang).lowercased()
        for (i, n) in names.enumerated() where i < idx.count && (n.lowercased().contains(langName) || n.lowercased().contains("[\(lang)]")) {
            player.currentVideoSubTitleIndex = idx[i].int32Value
            return
        }
        if let sub = subtitles.first(where: { $0.lang.lowercased() == lang }) { addSubtitle(sub) }
    }

    private func addSubtitle(_ sub: SubtitleItem) {
        guard let u = URL.lenient(sub.url) else { return }
        // VLC reads remote subtitle files itself.
        _ = player.addPlaybackSlave(u, type: .subtitle, enforce: true)
        Diag.log("subtitle \(sub.lang) \(sub.url.prefix(120))")
    }

    // MARK: Tick

    @objc func onTick() {
        guard let player = player else { return }
        let t = player.time.intValue
        let len = player.media?.length.intValue ?? 0
        let playing = player.isPlaying
        let st = player.state

        if playing && t > 0 && t != lastTime {
            if !startedPlaying {
                startedPlaying = true
                Diag.log("started at \(t) ms, length \(len) ms")
                showControls()
            }
            stuckSince = nil
            showSpinner(false)
        } else if wantPlaying && startedPlaying {
            if stuckSince == nil { stuckSince = Date() }
            if let s = stuckSince, Date().timeIntervalSince(s) > 1.2 { showSpinner(true, text: torrentHash != nil ? torrentStatus : "") }
        }
        lastTime = t

        // A dead link: VLC goes to error, or straight back to stopped without ever playing.
        if !startedPlaying, st == .stopped, let r = mediaReadyAt, Date().timeIntervalSince(r) > 3, errorView.isHidden {
            showError(torrentHash != nil ? "Torrent peers did not send data in time." : "This source isn't working. The link may have expired.")
        }
        if st == .error && errorView.isHidden {
            showError(startedPlaying ? "Playback stopped: the source stopped sending video." : "We couldn't start playback. Please try again.")
        }
        if st == .ended { onEnded() }

        if let ih = torrentHash, Date().timeIntervalSince(lastStats) > 1, !startedPlaying || stuckSince != nil {
            lastStats = Date()
            let fi = torrentFile
            Task { [weak self] in
                guard let s = await TorrentEngine.shared.stats(ih, file: fi) else { return }
                await MainActor.run {
                    guard let self = self else { return }
                    let speed = formatBytes(s.speed ?? 0) + "/s"
                    self.torrentStatus = "\(s.peers ?? 0) peers · \(speed)"
                    if !self.startedPlaying || self.stuckSince != nil { self.statusLabel.text = (self.startedPlaying ? "Buffering · " : "Buffering torrent stream · ") + self.torrentStatus }
                }
            }
        }
        if !startedPlaying, let r = mediaReadyAt, Date().timeIntervalSince(r) > (torrentHash != nil ? 90 : 45), errorView.isHidden {
            showError(torrentHash != nil ? "Torrent peers did not send data in time." : "This source isn't working.")
        }

        if !dragging && len > 0 {
            slider.value = Float(t) / Float(len)
            timeLabel.text = fmt(Int(t))
            durLabel.text = "-" + fmt(Int(max(0, len - t)))
        }
        if startedPlaying && Date().timeIntervalSince(lastSave) > 5 { saveProgress() }
        autoSubtitle()
        if startedPlaying { chaptersAndNext(t: Int(t), len: Int(len)) }
    }

    private func readChapters() {
        guard !chaptersRead else { return }
        let title = player.currentTitleIndex
        guard title >= 0 else { return }
        chaptersRead = true
        let raw = player.chapterDescriptions(ofTitle: title) as? [[String: Any]] ?? []
        chapters = raw.compactMap { d in
            let name = (d[VLCChapterDescriptionName] as? String) ?? ""
            let off = (d[VLCChapterDescriptionTimeOffset] as? NSNumber)?.intValue ?? 0
            let dur = (d[VLCChapterDescriptionDuration] as? NSNumber)?.intValue ?? 0
            return Chapter(name: name, start: off, end: off + dur)
        }
        if !chapters.isEmpty { Diag.log("chapters " + chapters.map { "\($0.name)@\($0.start / 1000)" }.joined(separator: ", ")) }
    }

    private static func matches(_ name: String, _ words: [String]) -> Bool {
        let n = name.lowercased()
        return words.contains { w in n == w || n.contains(w) }
    }

    private func chaptersAndNext(t: Int, len: Int) {
        readChapters()
        // Skip intro / recap
        var skipTarget: Int?
        var skipText = "Skip Intro"
        if let c = chapters.first(where: { t >= $0.start && t < $0.end - 1500 && Self.matches($0.name, ["intro", "opening", "recap", "previously", "op"]) && $0.name.count < 30 }) {
            skipTarget = c.end
            if Self.matches(c.name, ["recap", "previously"]) { skipText = "Skip Recap" }
        } else if !introSkipped && session.video != nil && chapters.isEmpty && t > 3_000 && t < 240_000 && len > 600_000 {
            skipTarget = t + AppSettings.shared.skipIntroSeconds * 1000
        }
        let creditsChapter = chapters.first { t >= $0.start && t < $0.end && Self.matches($0.name, ["credits", "ending", "outro", "end credits"]) }
        if let target = skipTarget {
            skipButton.setTitle("  \(skipText)  ", for: .normal)
            skipButton.tag = target
            skipButton.isHidden = !upNext.isHidden
        } else if creditsChapter != nil && nextVideo == nil {
            skipButton.setTitle("  Skip Credits  ", for: .normal)
            skipButton.tag = creditsChapter!.end
            skipButton.isHidden = false
        } else {
            skipButton.isHidden = true
        }

        // Up Next
        guard let nv = nextVideo else { return }
        let nearEnd = len > 120_000 && len - t <= 35_000
        if (nearEnd || creditsChapter != nil) && !upNextDismissed {
            if !nextLoading && nextStream == nil { prepareNext(nv) }
            if upNext.isHidden {
                upNext.configure(title: [nv.code, nv.title].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                upNext.isHidden = false
                skipButton.isHidden = true
                if AppSettings.shared.autoplayNext { startCountdown() }
            }
        }
    }

    private func prepareNext(_ nv: Video) {
        nextLoading = true
        let cur = session.stream
        let type = session.meta.type
        Task { [weak self] in
            var pick: StreamItem?
            if let addon = await AddonStore.shared.addon(base: cur.addonBase), let list = try? await AddonAPI.streams(addon, type: type, id: nv.id) {
                let playable = list.filter { $0.isPlayable }
                if let g = cur.behaviorHints?.bingeGroup { pick = playable.first { $0.behaviorHints?.bingeGroup == g } }
                if pick == nil, let ih = cur.infoHash { pick = playable.first { $0.infoHash == ih } }
                if pick == nil { pick = playable.first { $0.quality == cur.quality && $0.quality > 0 } ?? playable.first }
            }
            await MainActor.run {
                self?.nextStream = pick
                self?.nextLoading = false
                Diag.log("next stream \(pick?.text.prefix(80) ?? "none")")
            }
        }
    }

    private func startCountdown() {
        countdown = 10
        upNext.setCountdown(10)
        countdownTimer?.invalidate()
        countdownTimer = Timer.scheduledTimer(timeInterval: 1, target: self, selector: #selector(countdownTick), userInfo: nil, repeats: true)
    }

    @objc private func countdownTick() {
        guard var c = countdown else { return }
        c -= 1
        countdown = c
        upNext.setCountdown(c)
        if c <= 0 { stopCountdown(); playNext() }
    }

    private func stopCountdown() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        countdown = nil
        upNext.setCountdown(nil)
    }

    private var endedHandled = false
    private func onEnded() {
        guard !endedHandled else { return }
        endedHandled = true
        saveProgress(finished: true)
        if nextVideo != nil && AppSettings.shared.autoplayNext && !upNextDismissed {
            playNext()
        } else if nextVideo == nil {
            close()
        }
    }

    @objc private func playNext() {
        guard let nv = nextVideo else { return }
        stopCountdown()
        saveProgress(finished: true)
        if let ns = nextStream {
            switchTo(PlaySession(meta: session.meta, video: nv, stream: ns, episodes: session.episodes, localFile: nil))
        } else if nextLoading {
            showSpinner(true, text: "Selecting best quality")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.playNext() }
        } else {
            openSources(for: nv)
        }
    }

    func switchTo(_ s: PlaySession) {
        teardownMedia()
        session = s
        endedHandled = false
        start()
    }

    private func teardownMedia() {
        loadTask?.cancel()
        player.stop()
        if let ih = torrentHash { TorrentEngine.shared.release(ih) }
        torrentHash = nil
        torrentFile = nil
    }

    // MARK: Progress

    private func saveProgress(finished: Bool = false) {
        guard startedPlaying else { return }
        lastSave = Date()
        let len = Int(player.media?.length.intValue ?? 0)
        var pos = Int(player.time.intValue)
        if finished && len > 0 { pos = len }
        let stream = session.localFile == nil ? session.stream : nil
        LibraryStore.shared.record(videoId: session.videoId, meta: session.meta, video: session.video, position: pos, duration: len, stream: stream)
    }

    // MARK: Actions

    private var closed = false

    /// Stops everything and gives portrait back; once.
    private func shutdown() {
        guard !closed else { return }
        closed = true
        saveProgress()
        tick?.invalidate()
        stopCountdown()
        teardownMedia()
        player.drawable = nil
        AppDelegate.orientationMask = .portrait
        if Diag.player === self { Diag.player = nil }
    }

    @objc func close() {
        shutdown()
        let presenter = presentingViewController
        dismiss(animated: true) {
            presenter?.setNeedsUpdateOfSupportedInterfaceOrientations()
            presenter?.view.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
        }
    }

    @objc private func togglePlay() {
        if player.isPlaying { player.pause(); wantPlaying = false } else { player.play(); wantPlaying = true }
        updatePlayIcon(playing: !player.isPlaying)
        showControls()
    }

    private func updatePlayIcon(playing: Bool) {
        playButton.setImage(UIImage(systemName: playing ? "pause.fill" : "play.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 40, weight: .bold)), for: .normal)
    }

    @objc private func back10() { seek(by: -10) }
    @objc private func fwd10() { seek(by: 10) }

    private func seek(by s: Int32) {
        if s > 0 { player.jumpForward(s) } else { player.jumpBackward(-s) }
        showControls()
    }

    func seek(toMs ms: Int) {
        player.time = VLCTime(int: Int32(ms))
    }

    @objc private func skipTapped() {
        introSkipped = true
        player.time = VLCTime(int: Int32(skipButton.tag))
        skipButton.isHidden = true
    }

    @objc private func sliderDown() { dragging = true; showControls(autoHide: false) }
    @objc private func sliderMoved() {
        let len = player.media?.length.intValue ?? 0
        timeLabel.text = fmt(Int(Float(len) * slider.value))
    }
    @objc private func sliderUp() {
        dragging = false
        player.position = slider.value
        showControls()
    }

    @objc private func aspectTapped() {
        fillMode.toggle()
        applyAspect()
        showControls()
    }

    private func applyAspect() {
        if fillMode {
            let w = Int(view.bounds.width), h = Int(view.bounds.height)
            player.videoCropGeometry = strdup("\(max(w, h)):\(min(w, h))")
        } else {
            player.videoCropGeometry = nil
        }
        aspectButton.setImage(UIImage(systemName: fillMode ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"), for: .normal)
    }

    private func openSources(for video: Video?) {
        player.pause()
        let meta = session.meta
        let eps = session.episodes
        let picker = StreamPickerView(meta: meta, video: video, mode: .play) { [weak self] stream in
            self?.dismiss(animated: true) {
                self?.switchTo(PlaySession(meta: meta, video: video, stream: stream, episodes: eps, localFile: nil))
            }
        }
        let host = UIHostingController(rootView: AnyView(picker.withStores()))
        host.modalPresentationStyle = .pageSheet
        host.overrideUserInterfaceStyle = .dark
        present(host, animated: true)
    }

    @objc private func sourcesTapped() { openSources(for: session.video) }

    // MARK: Menus

    private func tracksMenu() -> UIMenu {
        UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in
            guard let self = self else { done([]); return }
            done(self.buildTrackItems())
        }])
    }

    private func buildTrackItems() -> [UIMenuElement] {
        var out: [UIMenuElement] = []
        let an = (player.audioTrackNames as? [String]) ?? []
        let ai = (player.audioTrackIndexes as? [NSNumber]) ?? []
        let audio = zip(an, ai).filter { $0.1.int32Value >= 0 }.map { name, idx in
            UIAction(title: name, state: idx.int32Value == self.player.currentAudioTrackIndex ? .on : .off) { [weak self] _ in
                self?.player.currentAudioTrackIndex = idx.int32Value
            }
        }
        if !audio.isEmpty { out.append(UIMenu(title: "Audio", options: .displayInline, children: audio)) }

        let sn = (player.videoSubTitlesNames as? [String]) ?? []
        let si = (player.videoSubTitlesIndexes as? [NSNumber]) ?? []
        var subs: [UIMenuElement] = zip(sn, si).map { name, idx in
            UIAction(title: idx.int32Value < 0 ? "Off" : name, state: idx.int32Value == self.player.currentVideoSubTitleIndex ? .on : .off) { [weak self] _ in
                self?.player.currentVideoSubTitleIndex = idx.int32Value
            }
        }
        if subs.isEmpty { subs.append(UIAction(title: "Off", state: .on) { _ in }) }
        out.append(UIMenu(title: "Subtitles", options: .displayInline, children: subs))

        if !subtitles.isEmpty {
            var byLang: [String: [SubtitleItem]] = [:]
            for s in subtitles { byLang[s.lang.lowercased(), default: []].append(s) }
            let pref = AppSettings.shared.subtitleLanguage
            let langs = byLang.keys.sorted { a, b in
                if (a == pref) != (b == pref) { return a == pref }
                return Languages.name(a) < Languages.name(b)
            }
            let menus = langs.map { l -> UIMenuElement in
                let items = byLang[l]!.prefix(15).enumerated().map { i, s in
                    UIAction(title: "\(Languages.name(l)) \(i + 1)") { [weak self] _ in self?.addSubtitle(s) }
                }
                return UIMenu(title: "\(Languages.name(l)) (\(byLang[l]!.count))", children: Array(items))
            }
            out.append(UIMenu(title: "Download Subtitles", image: UIImage(systemName: "arrow.down.circle"), children: menus))
        } else if !subtitlesLoaded {
            out.append(UIAction(title: "Downloading subtitles…", attributes: .disabled) { _ in })
        }
        let delay = Double(player.currentVideoSubTitleDelay) / 1_000_000
        out.append(UIMenu(title: String(format: "Subtitle Timing (%+.1fs)", delay), children: [
            UIAction(title: "Show earlier (−0.5 s)") { [weak self] _ in self?.player.currentVideoSubTitleDelay -= 500_000 },
            UIAction(title: "Show later (+0.5 s)") { [weak self] _ in self?.player.currentVideoSubTitleDelay += 500_000 },
            UIAction(title: "Reset") { [weak self] _ in self?.player.currentVideoSubTitleDelay = 0 },
        ]))
        return out
    }

    private func speedMenu() -> UIMenu {
        UIMenu(title: "Playback Speed", children: [UIDeferredMenuElement.uncached { [weak self] done in
            guard let self = self else { done([]); return }
            done([0.5, 0.75, 1, 1.25, 1.5, 2].map { r in
                UIAction(title: r == 1 ? "Normal" : "\(r)×", state: Float(r) == self.rate ? .on : .off) { [weak self] _ in
                    self?.rate = Float(r)
                    self?.player.rate = Float(r)
                }
            })
        }])
    }

    // MARK: UI

    private func buildUI() {
        videoHost.backgroundColor = .black
        videoHost.isUserInteractionEnabled = false
        add(videoHost, fill: true)
        videoView.backgroundColor = .black
        videoView.isUserInteractionEnabled = false
        videoView.translatesAutoresizingMaskIntoConstraints = false
        videoHost.addSubview(videoView)
        NSLayoutConstraint.activate([
            videoView.topAnchor.constraint(equalTo: videoHost.topAnchor), videoView.bottomAnchor.constraint(equalTo: videoHost.bottomAnchor),
            videoView.leadingAnchor.constraint(equalTo: videoHost.leadingAnchor), videoView.trailingAnchor.constraint(equalTo: videoHost.trailingAnchor),
        ])

        add(controls, fill: true)
        controls.addSubview(topShade)
        controls.addSubview(bottomShade)
        [topShade, bottomShade].forEach { $0.translatesAutoresizingMaskIntoConstraints = false }

        let sym = { (n: String, s: CGFloat) in UIImage(systemName: n, withConfiguration: UIImage.SymbolConfiguration(pointSize: s, weight: .semibold)) }
        closeButton.setImage(sym("xmark", 20), for: .normal)
        closeButton.addTarget(self, action: #selector(close), for: .touchUpInside)
        titleLabel.font = .systemFont(ofSize: 17, weight: .bold)
        subLabel.font = .systemFont(ofSize: 13, weight: .medium)
        subLabel.textColor = UIColor(white: 1, alpha: 0.7)
        titleLabel.textColor = .white
        updatePlayIcon(playing: true)
        playButton.addTarget(self, action: #selector(togglePlay), for: .touchUpInside)
        backButton.setImage(sym("gobackward.10", 30), for: .normal)
        backButton.addTarget(self, action: #selector(back10), for: .touchUpInside)
        fwdButton.setImage(sym("goforward.10", 30), for: .normal)
        fwdButton.addTarget(self, action: #selector(fwd10), for: .touchUpInside)
        slider.minimumTrackTintColor = Theme.accentUI
        slider.maximumTrackTintColor = UIColor(white: 1, alpha: 0.3)
        slider.setThumbImage(Self.thumb(), for: .normal)
        slider.addTarget(self, action: #selector(sliderDown), for: .touchDown)
        slider.addTarget(self, action: #selector(sliderMoved), for: .valueChanged)
        slider.addTarget(self, action: #selector(sliderUp), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        for l in [timeLabel, durLabel] {
            l.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
            l.textColor = .white
            l.text = "0:00"
        }
        tracksButton.setImage(sym("captions.bubble", 18), for: .normal)
        tracksButton.setTitle(" Audio & Subtitles", for: .normal)
        tracksButton.menu = tracksMenu()
        tracksButton.showsMenuAsPrimaryAction = true
        speedButton.setImage(sym("speedometer", 18), for: .normal)
        speedButton.setTitle(" Speed", for: .normal)
        speedButton.menu = speedMenu()
        speedButton.showsMenuAsPrimaryAction = true
        aspectButton.addTarget(self, action: #selector(aspectTapped), for: .touchUpInside)
        aspectButton.setImage(sym("arrow.up.left.and.arrow.down.right", 18), for: .normal)
        sourcesButton.setImage(sym("square.stack.3d.up", 18), for: .normal)
        sourcesButton.setTitle(" Sources", for: .normal)
        sourcesButton.addTarget(self, action: #selector(sourcesTapped), for: .touchUpInside)
        nextButton.setImage(sym("forward.end.fill", 18), for: .normal)
        nextButton.setTitle(" Next Episode", for: .normal)
        nextButton.addTarget(self, action: #selector(playNext), for: .touchUpInside)
        for b in [closeButton, playButton, backButton, fwdButton, tracksButton, speedButton, aspectButton, sourcesButton, nextButton] {
            b.tintColor = .white
            b.setTitleColor(.white, for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        }
        if session.localFile != nil { sourcesButton.isHidden = true }

        let titles = UIStackView(arrangedSubviews: [titleLabel, subLabel])
        titles.axis = .vertical
        let top = UIStackView(arrangedSubviews: [closeButton, titles, UIView()])
        top.spacing = 16
        top.alignment = .center
        let center = UIStackView(arrangedSubviews: [backButton, playButton, fwdButton])
        center.spacing = 64
        center.alignment = .center
        let bar = UIStackView(arrangedSubviews: [timeLabel, slider, durLabel])
        bar.spacing = 12
        bar.alignment = .center
        let tools = UIStackView(arrangedSubviews: [tracksButton, speedButton, sourcesButton, UIView(), nextButton, aspectButton])
        tools.spacing = 22
        tools.alignment = .center
        let bottom = UIStackView(arrangedSubviews: [bar, tools])
        bottom.axis = .vertical
        bottom.spacing = 6
        for v in [top, center, bottom] { v.translatesAutoresizingMaskIntoConstraints = false; controls.addSubview(v) }
        let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            topShade.topAnchor.constraint(equalTo: controls.topAnchor), topShade.leadingAnchor.constraint(equalTo: controls.leadingAnchor),
            topShade.trailingAnchor.constraint(equalTo: controls.trailingAnchor), topShade.heightAnchor.constraint(equalToConstant: 110),
            bottomShade.bottomAnchor.constraint(equalTo: controls.bottomAnchor), bottomShade.leadingAnchor.constraint(equalTo: controls.leadingAnchor),
            bottomShade.trailingAnchor.constraint(equalTo: controls.trailingAnchor), bottomShade.heightAnchor.constraint(equalToConstant: 150),
            top.topAnchor.constraint(equalTo: g.topAnchor, constant: 14), top.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 12),
            top.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -12),
            center.centerXAnchor.constraint(equalTo: controls.centerXAnchor), center.centerYAnchor.constraint(equalTo: controls.centerYAnchor),
            bottom.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 12), bottom.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -12),
            bottom.bottomAnchor.constraint(equalTo: g.bottomAnchor, constant: -6),
            closeButton.widthAnchor.constraint(equalToConstant: 36), closeButton.heightAnchor.constraint(equalToConstant: 36),
        ])

        spinner.color = .white
        spinner.hidesWhenStopped = true
        statusLabel.textColor = .white
        statusLabel.font = .systemFont(ofSize: 14, weight: .medium)
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 2
        let status = UIStackView(arrangedSubviews: [spinner, statusLabel])
        status.axis = .vertical
        status.spacing = 10
        status.isUserInteractionEnabled = false
        status.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(status)

        skipButton.backgroundColor = UIColor(white: 1, alpha: 0.92)
        skipButton.setTitleColor(.black, for: .normal)
        skipButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .bold)
        skipButton.layer.cornerRadius = 8
        skipButton.contentEdgeInsets = UIEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        skipButton.addTarget(self, action: #selector(skipTapped), for: .touchUpInside)
        skipButton.isHidden = true
        skipButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(skipButton)

        upNext.isHidden = true
        upNext.onPlay = { [weak self] in self?.playNext() }
        upNext.onDismiss = { [weak self] in self?.upNextDismissed = true; self?.stopCountdown(); self?.upNext.isHidden = true }
        upNext.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(upNext)

        errorView.isHidden = true
        errorView.onRetry = { [weak self] in self?.errorView.isHidden = true; self?.openSources(for: self?.session.video) }
        errorView.onClose = { [weak self] in self?.close() }
        errorView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(errorView)

        NSLayoutConstraint.activate([
            status.centerXAnchor.constraint(equalTo: view.centerXAnchor), status.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: 60),
            status.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
            skipButton.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -24), skipButton.bottomAnchor.constraint(equalTo: g.bottomAnchor, constant: -96),
            upNext.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -24), upNext.bottomAnchor.constraint(equalTo: g.bottomAnchor, constant: -96),
            upNext.widthAnchor.constraint(equalToConstant: 300),
            errorView.centerXAnchor.constraint(equalTo: view.centerXAnchor), errorView.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            errorView.widthAnchor.constraint(equalToConstant: 380),
        ])

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        let dbl = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        tap.name = "mybox.tap"
        dbl.name = "mybox.doubletap"
        dbl.numberOfTapsRequired = 2
        tap.require(toFail: dbl)
        tap.delegate = self
        dbl.delegate = self
        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(dbl)
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        pinch.name = "mybox.pinch"
        pinch.delegate = self
        view.addGestureRecognizer(pinch)
        showControls()
    }

    private func add(_ v: UIView, fill: Bool) {
        v.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(v)
        NSLayoutConstraint.activate([
            v.topAnchor.constraint(equalTo: view.topAnchor), v.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            v.leadingAnchor.constraint(equalTo: view.leadingAnchor), v.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
    }

    private static func thumb() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { _ in
            UIColor.white.setFill()
            UIBezierPath(ovalIn: CGRect(x: 1, y: 1, width: 14, height: 14)).fill()
        }
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        Diag.log("tap: controls were \(controls.alpha > 0.5 ? "shown" : "hidden")")
        if controls.alpha > 0.5 { hideControls() } else { showControls() }
    }

    @objc private func doubleTapped(_ g: UITapGestureRecognizer) {
        let x = g.location(in: view).x
        if x < view.bounds.width / 3 { seek(by: -10) } else if x > view.bounds.width * 2 / 3 { seek(by: 10) } else { togglePlay() }
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        guard g.state == .ended else { return }
        if (g.scale > 1.05 && !fillMode) || (g.scale < 0.95 && fillMode) { aspectTapped() }
    }

    func showControls(autoHide: Bool = true) {
        updatePlayIcon(playing: player?.isPlaying ?? true || !startedPlaying)
        UIView.animate(withDuration: 0.2) { self.controls.alpha = 1 }
        hideWork?.cancel()
        guard autoHide else { return }
        let w = DispatchWorkItem { [weak self] in
            guard let self = self, !self.dragging, self.player.isPlaying else { return }
            self.hideControls()
        }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: w)
    }

    private func hideControls() {
        UIView.animate(withDuration: 0.25) { self.controls.alpha = 0 }
    }

    private func showSpinner(_ on: Bool, text: String = "") {
        if on {
            spinner.startAnimating()
            if !text.isEmpty || statusLabel.text?.isEmpty != false { statusLabel.text = text }
            statusLabel.isHidden = false
        } else {
            spinner.stopAnimating()
            statusLabel.isHidden = true
        }
    }

    private func showError(_ msg: String) {
        Diag.log("error: \(msg)")
        showSpinner(false)
        errorView.configure(message: msg, canRetry: session.localFile == nil)
        errorView.isHidden = false
        showControls(autoHide: false)
    }

    private func fmt(_ ms: Int) -> String {
        let s = max(0, ms / 1000)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    /// For the test hooks.
    var diagState: String {
        let t = player.time.intValue, len = player.media?.length.intValue ?? 0
        return "player state=\(player.state.rawValue) playing=\(player.isPlaying) started=\(startedPlaying) t=\(t) len=\(len) " +
            "subs=\(subtitles.count) embeddedSubs=\((player.videoSubTitlesNames as? [String])?.count ?? 0) audio=\((player.audioTrackNames as? [String])?.count ?? 0) " +
            "torrent=\(torrentHash ?? "-") status=\"\(statusLabel.isHidden ? "" : (statusLabel.text ?? ""))\" error=\(errorView.isHidden ? "-" : errorView.message) " +
            "skip=\(skipButton.isHidden ? "-" : (skipButton.title(for: .normal) ?? "")) upNext=\(!upNext.isHidden) next=\(nextVideo?.id ?? "-") video=\(player.videoSize) " +
            "controls=\(controls.alpha > 0.5 ? "shown" : "hidden")"
    }

    /// For the test hooks: every gesture recognizer in the player, and which of them a tap on the picture reaches.
    var diagGestures: String {
        func label(_ g: UIGestureRecognizer) -> String { g.name ?? String(describing: type(of: g)) }
        var all: [String] = []
        func walk(_ v: UIView) {
            for g in v.gestureRecognizers ?? [] {
                all.append("\(label(g)) on \(type(of: v))\(v.isUserInteractionEnabled ? "" : " (takes no touches)")")
            }
            v.subviews.forEach(walk)
        }
        walk(view)
        // Where a tap lands with the controls hidden: hit-test like UIKit does, then every recognizer from that view up.
        let saved = controls.alpha
        controls.alpha = 0
        let p = CGPoint(x: view.bounds.width * 0.7, y: view.bounds.height * 0.35)
        let hit = view.hitTest(p, with: nil)
        controls.alpha = saved
        var reach: [String] = []
        var v = hit
        while let x = v {
            for g in x.gestureRecognizers ?? [] where g.isEnabled { reach.append(label(g)) }
            if x === view { break }
            v = x.superview
        }
        return "recognizers: \(all.joined(separator: "; ")) || a tap on the picture lands on \(hit.map { String(describing: type(of: $0)) } ?? "-") and reaches: \(reach.joined(separator: ", "))"
    }
}

extension PlayerViewController: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var v: UIView? = touch.view
        while let x = v { if x is UIControl || x === upNext || x === errorView { return false }; v = x.superview }
        return true
    }

    /// Never lose a tap to a recognizer that isn't ours (the order between our own tap and double tap still holds).
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
}

/// Lets a repeating timer call the player without keeping it alive.
final class WeakTarget: NSObject {
    weak var target: PlayerViewController?
    init(_ t: PlayerViewController) { target = t }
    @objc func fire(_ timer: Timer) {
        if let t = target { t.onTick() } else { timer.invalidate() }
    }
}

final class GradientView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }
    init(top: Bool) {
        super.init(frame: .zero)
        let g = layer as! CAGradientLayer
        g.colors = [UIColor(white: 0, alpha: 0.75).cgColor, UIColor.clear.cgColor]
        g.startPoint = CGPoint(x: 0.5, y: top ? 0 : 1)
        g.endPoint = CGPoint(x: 0.5, y: top ? 1 : 0)
        isUserInteractionEnabled = false
    }
    required init?(coder: NSCoder) { fatalError() }
}

final class UpNextView: UIView {
    var onPlay: (() -> Void)?
    var onDismiss: (() -> Void)?
    private let label = UILabel()
    private let title = UILabel()
    private let play = UIButton(type: .system)
    private let x = UIButton(type: .system)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(white: 0.08, alpha: 0.92)
        layer.cornerRadius = 12
        label.text = "Up Next"
        label.font = .systemFont(ofSize: 12, weight: .bold)
        label.textColor = Theme.accentUI
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.textColor = .white
        title.numberOfLines = 2
        play.backgroundColor = .white
        play.setTitleColor(.black, for: .normal)
        play.titleLabel?.font = .systemFont(ofSize: 15, weight: .bold)
        play.layer.cornerRadius = 8
        play.setTitle("▶︎  Play Next Episode", for: .normal)
        play.addTarget(self, action: #selector(p), for: .touchUpInside)
        x.setImage(UIImage(systemName: "xmark"), for: .normal)
        x.tintColor = UIColor(white: 1, alpha: 0.7)
        x.addTarget(self, action: #selector(d), for: .touchUpInside)
        let head = UIStackView(arrangedSubviews: [label, UIView(), x])
        let s = UIStackView(arrangedSubviews: [head, title, play])
        s.axis = .vertical
        s.spacing = 8
        s.translatesAutoresizingMaskIntoConstraints = false
        addSubview(s)
        NSLayoutConstraint.activate([
            s.topAnchor.constraint(equalTo: topAnchor, constant: 12), s.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            s.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14), s.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            play.heightAnchor.constraint(equalToConstant: 40),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    func configure(title t: String) { title.text = t }
    func setCountdown(_ c: Int?) { play.setTitle(c.map { "▶︎  Next Episode in \($0)" } ?? "▶︎  Play Next Episode", for: .normal) }
    @objc private func p() { onPlay?() }
    @objc private func d() { onDismiss?() }
}

final class ErrorCardView: UIView {
    var onRetry: (() -> Void)?
    var onClose: (() -> Void)?
    private(set) var message = ""
    private let label = UILabel()
    private let retry = UIButton(type: .system)
    private let closeB = UIButton(type: .system)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(white: 0.1, alpha: 0.95)
        layer.cornerRadius = 14
        let icon = UIImageView(image: UIImage(systemName: "exclamationmark.triangle.fill"))
        icon.tintColor = Theme.accentUI
        icon.contentMode = .scaleAspectFit
        label.textColor = .white
        label.numberOfLines = 0
        label.textAlignment = .center
        label.font = .systemFont(ofSize: 15, weight: .medium)
        retry.setTitle("Try another source", for: .normal)
        retry.backgroundColor = .white
        retry.setTitleColor(.black, for: .normal)
        retry.layer.cornerRadius = 8
        retry.titleLabel?.font = .systemFont(ofSize: 15, weight: .bold)
        retry.addTarget(self, action: #selector(r), for: .touchUpInside)
        closeB.setTitle("Close", for: .normal)
        closeB.setTitleColor(.white, for: .normal)
        closeB.addTarget(self, action: #selector(c), for: .touchUpInside)
        let s = UIStackView(arrangedSubviews: [icon, label, retry, closeB])
        s.axis = .vertical
        s.spacing = 12
        s.translatesAutoresizingMaskIntoConstraints = false
        addSubview(s)
        NSLayoutConstraint.activate([
            s.topAnchor.constraint(equalTo: topAnchor, constant: 18), s.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            s.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18), s.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
            icon.heightAnchor.constraint(equalToConstant: 30), retry.heightAnchor.constraint(equalToConstant: 42),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    func configure(message m: String, canRetry: Bool) { message = m; label.text = m; retry.isHidden = !canRetry }
    @objc private func r() { onRetry?() }
    @objc private func c() { onClose?() }
}

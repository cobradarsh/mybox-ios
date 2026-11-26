import Foundation
import UIKit

struct DownloadItem: Codable, Identifiable, Hashable {
    enum State: String, Codable { case queued, downloading, done, failed }
    var id: String
    var meta: MetaItem          // lite
    var video: Video?
    var stream: StreamItem
    var state: State = .queued
    var received: Int64 = 0
    var total: Int64 = 0
    var file: String?           // name inside Documents/Downloads
    var error: String?
    var createdAt = Date()

    var title: String { meta.name }
    var subtitle: String {
        guard let v = video else { return meta.year ?? "" }
        return [v.code, v.title].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
    var fraction: Double { total > 0 ? min(1, Double(received) / Double(total)) : 0 }
    var fileURL: URL? { file.map { Paths.downloads.appendingPathComponent($0) } }
    var videoId: String { video?.id ?? meta.id }
}

/// Saves streams for offline: web links with a background URLSession, torrents through the engine.
final class DownloadManager: NSObject, ObservableObject, URLSessionDownloadDelegate {
    static let shared = DownloadManager()
    @Published private(set) var items: [DownloadItem] = []
    var backgroundCompletion: (() -> Void)?

    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.background(withIdentifier: "com.cobradarsh.mybox.downloads")
        c.isDiscretionary = false
        c.sessionSendsLaunchEvents = true
        c.allowsCellularAccess = true
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()
    private var lastUI: [String: Date] = [:]
    private var torrentTimer: Timer?

    private override init() {
        super.init()
        items = loadJSON([DownloadItem].self, "downloads.json") ?? []
        // Files can vanish (iOS clears nothing in Documents, but a restore can): mark those failed.
        for i in items.indices where items[i].state == .done && !(items[i].fileURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false) {
            items[i].state = .failed
            items[i].error = "File missing"
        }
    }

    /// Info hashes of unfinished torrent downloads (their cached pieces are kept at launch).
    var activeTorrentHashes: Set<String> {
        Set(items.filter { $0.stream.isTorrent && $0.state != .done && $0.state != .failed }.compactMap { $0.stream.infoHash })
    }

    func start() {
        _ = session   // reconnects to downloads that ran while the app was closed
        session.getAllTasks { tasks in
            let running = Set(tasks.compactMap { $0.taskDescription })
            DispatchQueue.main.async {
                for i in self.items.indices where !self.items[i].stream.isTorrent && self.items[i].state == .downloading && !running.contains(self.items[i].id) {
                    self.items[i].state = .failed
                    self.items[i].error = "Download failed"
                }
                self.save()
                self.resumeTorrents()
            }
        }
    }

    private func save() { saveJSON(items, "downloads.json") }

    private func update(_ id: String, _ f: (inout DownloadItem) -> Void) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        f(&items[i])
    }

    func item(for videoId: String) -> DownloadItem? { items.first { $0.videoId == videoId && $0.state != .failed } }

    @discardableResult
    func enqueue(meta: MetaItem, video: Video?, stream: StreamItem) -> String? {
        if stream.isTorrent == false, let u = stream.url?.lowercased(), u.contains(".m3u8") || u.contains("/hls") || u.contains("/manifest") {
            return "This source is a live playlist (HLS) and can't be saved. Pick another source."
        }
        if stream.url == nil && stream.infoHash == nil { return "This source can't be downloaded." }
        let item = DownloadItem(id: UUID().uuidString, meta: meta.lite, video: video, stream: stream)
        items.insert(item, at: 0)
        save()
        if stream.isTorrent { startTorrent(item.id) } else { startHTTP(item) }
        return nil
    }

    func delete(_ id: String) {
        guard let it = items.first(where: { $0.id == id }) else { return }
        if let u = it.fileURL { try? FileManager.default.removeItem(at: u) }
        session.getAllTasks { tasks in tasks.filter { $0.taskDescription == id }.forEach { $0.cancel() } }
        if let ih = it.stream.infoHash, it.stream.isTorrent, it.state != .done,
           !items.contains(where: { $0.id != id && $0.stream.infoHash == ih && $0.state != .done }) {
            Task { await TorrentEngine.shared.drop(ih, purge: true) }
        }
        items.removeAll { $0.id == id }
        save()
    }

    func retry(_ id: String) {
        guard let it = items.first(where: { $0.id == id }) else { return }
        update(id) { $0.state = .queued; $0.error = nil; $0.received = 0 }
        save()
        if it.stream.isTorrent { startTorrent(id) } else { startHTTP(it) }
    }

    // MARK: Web links

    private func startHTTP(_ item: DownloadItem) {
        guard let s = item.stream.url, let url = URL(string: s) else { return }
        var req = URLRequest(url: url)
        for (k, v) in item.stream.behaviorHints?.requestHeaders ?? [:] { req.setValue(v, forHTTPHeaderField: k) }
        let task = session.downloadTask(with: req)
        task.taskDescription = item.id
        task.resume()
        update(item.id) { $0.state = .downloading }
        save()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let id = downloadTask.taskDescription else { return }
        DispatchQueue.main.async {
            if let t = self.lastUI[id], Date().timeIntervalSince(t) < 0.5 { return }
            self.lastUI[id] = Date()
            self.update(id) {
                $0.state = .downloading
                $0.received = totalBytesWritten
                $0.total = max(totalBytesExpectedToWrite, 0)
            }
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let id = downloadTask.taskDescription else { return }
        let resp = downloadTask.response as? HTTPURLResponse
        if let code = resp?.statusCode, !(200..<300).contains(code) {
            DispatchQueue.main.async { self.update(id) { $0.state = .failed; $0.error = "Download request failed (\(code))" }; self.save() }
            return
        }
        let mime = resp?.mimeType?.lowercased() ?? ""
        if mime.contains("mpegurl") || mime.contains("html") || mime.contains("json") {
            DispatchQueue.main.async { self.update(id) { $0.state = .failed; $0.error = "That source isn't a video file." }; self.save() }
            return
        }
        var ext = (downloadTask.originalRequest?.url?.pathExtension ?? "").lowercased()
        if !TorrentEngine.videoExtensions.contains(ext) {
            ext = (resp?.suggestedFilename.map { ($0 as NSString).pathExtension.lowercased() }) ?? ""
        }
        if !TorrentEngine.videoExtensions.contains(ext) { ext = mime.contains("matroska") ? "mkv" : "mp4" }
        let name = "\(id).\(ext)"
        let dest = Paths.downloads.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.moveItem(at: location, to: dest)
            let attrs = try? FileManager.default.attributesOfItem(atPath: dest.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            DispatchQueue.main.async {
                self.update(id) { $0.state = .done; $0.file = name; $0.received = size; $0.total = size }
                self.save()
            }
        } catch {
            DispatchQueue.main.async { self.update(id) { $0.state = .failed; $0.error = error.localizedDescription }; self.save() }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let id = task.taskDescription, let error = error else { return }
        if (error as NSError).code == NSURLErrorCancelled { return }
        DispatchQueue.main.async {
            self.update(id) { $0.state = .failed; $0.error = error.localizedDescription }
            self.save()
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            self.backgroundCompletion?()
            self.backgroundCompletion = nil
        }
    }

    // MARK: Torrents (only while the app is open)

    private func resumeTorrents() {
        for it in items where it.stream.isTorrent && (it.state == .downloading || it.state == .queued) { startTorrent(it.id) }
    }

    private var torrentFile: [String: Int] = [:]

    private func startTorrent(_ id: String) {
        guard let it = items.first(where: { $0.id == id }), let ih = it.stream.infoHash else { return }
        update(id) { $0.state = .downloading; $0.error = nil }
        Task {
            do {
                let info = try await TorrentEngine.shared.add(infoHash: ih, trackers: it.stream.trackers, wait: 120, hold: false)
                guard let f = TorrentEngine.pickFile(info, stream: it.stream) else { throw TorrentEngine.EngineError(errorDescription: "No video in this torrent.") }
                _ = try await TorrentEngine.shared.download(ih, file: f.i)
                await MainActor.run {
                    self.torrentFile[id] = f.i
                    self.update(id) { $0.total = f.size }
                    self.save()
                    self.ensureTimer()
                }
            } catch {
                await MainActor.run {
                    self.update(id) { $0.state = .failed; $0.error = error.localizedDescription }
                    self.save()
                }
            }
        }
    }

    private func ensureTimer() {
        guard torrentTimer == nil else { return }
        torrentTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.pollTorrents() }
    }

    private var finishing: Set<String> = []

    private func pollTorrents() {
        let active = items.filter { $0.stream.isTorrent && $0.state == .downloading && torrentFile[$0.id] != nil }
        if active.isEmpty { torrentTimer?.invalidate(); torrentTimer = nil; return }
        for it in active {
            guard let ih = it.stream.infoHash, let fi = torrentFile[it.id], !finishing.contains(it.id) else { continue }
            Task {
                guard let st = try? await TorrentEngine.shared.fileState(ih, file: fi) else { return }
                await MainActor.run {
                    self.update(it.id) { $0.received = st.done; $0.total = st.size }
                    if st.size > 0 && st.done >= st.size { self.finishTorrent(it.id, ih: ih, path: st.path) }
                }
            }
        }
    }

    private func finishTorrent(_ id: String, ih: String, path: String) {
        finishing.insert(id)
        Task {
            await TorrentEngine.shared.drop(ih, purge: false)
            let ext = (path as NSString).pathExtension.isEmpty ? "mkv" : (path as NSString).pathExtension.lowercased()
            let name = "\(id).\(ext)"
            let dest = Paths.downloads.appendingPathComponent(name)
            var err: String?
            do {
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(atPath: path, toPath: dest.path)
                try? FileManager.default.removeItem(at: Paths.torrents.appendingPathComponent(ih))
            } catch { err = error.localizedDescription }
            let failure = err
            await MainActor.run {
                self.finishing.remove(id)
                self.torrentFile[id] = nil
                self.update(id) {
                    if let e = failure { $0.state = .failed; $0.error = e } else { $0.state = .done; $0.file = name; $0.received = $0.total }
                }
                self.save()
            }
        }
    }

    func totalSize() -> Int64 { directorySize(Paths.downloads) }
}

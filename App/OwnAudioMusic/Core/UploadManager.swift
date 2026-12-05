import Foundation
import MusicLibrary
import Observation
import OwnAudioKit
import UniformTypeIdentifiers
import os

/// Songs on their way from this device to an own.audio server, one file at a time per song,
/// a few at once. The picker's access to a file ends with its screen, so each picked file or
/// folder is kept as a bookmark; a song is copied into the app's own folder only just before
/// its upload (a big folder never takes its size twice) and the copy goes once the song is
/// made. The file goes straight into storage through a background `URLSession`, which carries
/// on with the app in the background or gone; then one call makes the song, with an
/// idempotency key so a retry cannot make two. The tags are read by the server, as for the web
/// app's upload, and the song is private to its uploader, as there.
@Observable
@MainActor
final class UploadManager: NSObject {
    enum Stage: String, Codable {
        case waiting, copying, linking, sending, creating, done, failed
    }

    struct Job: Codable, Equatable, Identifiable {
        let id: String
        let batchId: String
        let serverId: UUID
        /// Which picked item it came from (`roots`), and where below it; `""` for a picked file.
        let rootId: String
        let relativePath: String
        let fileName: String
        var stage: Stage = .waiting
        var localName: String?
        var contentType: String?
        var sizeBytes: Int64?
        var uploadId: String?
        var uploadURL: URL?
        var uploadMethod: String?
        var uploadHeaders: [String: String]?
        var trackId: String?
        var failure: String?
        /// Where it failed: a song whose file is already in storage is only made again.
        var failedAt: Stage?
        let addedAt: Date
    }

    private struct Saved: Codable {
        var jobs: [Job]
        var roots: [String: Data]
    }

    private(set) var jobs: [Job] = []
    /// Picked files and folders, as bookmarks, until their last song is done.
    private var roots: [String: Data] = [:]
    /// Bytes sent per job, for progress.
    private(set) var sent: [String: Int64] = [:]
    /// Rises with every song made, so screens showing the library load it again.
    private(set) var madeCount = 0
    var clientProvider: ((UUID) -> OwnAudioClient?)?
    var backgroundCompletion: (() -> Void)?

    static let sessionIdentifier = "audio.own.musicplayer.uploads"
    /// Songs worked on at once; the rest wait, so their links don't expire unused.
    private static let parallel = 3
    private let directory: URL
    private let indexURL: URL
    private var session: URLSession!
    private var tasks: [String: URLSessionUploadTask] = [:]
    private var working: Set<String> = []
    private let log = Logger(subsystem: "audio.own.musicplayer", category: "uploads")

    override init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        directory = base.appendingPathComponent("Uploads", isDirectory: true)
        indexURL = directory.appendingPathComponent("index.json")
        super.init()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var excluded = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? excluded.setResourceValues(values)
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.timeoutIntervalForResource = 6 * 60 * 60
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        if let data = try? Data(contentsOf: indexURL), let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            jobs = saved.jobs
            roots = saved.roots
        }
        // A copy or a call cut short by the app ending is simply started again.
        for index in jobs.indices where jobs[index].stage == .copying || jobs[index].stage == .linking {
            jobs[index].stage = .waiting
        }
    }

    // MARK: - What the screens show

    func jobs(on serverId: UUID) -> [Job] { jobs.filter { $0.serverId == serverId } }

    /// Songs still to go on a server, failed ones aside.
    func pendingCount(on serverId: UUID) -> Int { jobs(on: serverId).filter { $0.stage != .done && $0.stage != .failed }.count }
    func failedCount(on serverId: UUID) -> Int { jobs(on: serverId).filter { $0.stage == .failed }.count }
    func doneCount(on serverId: UUID) -> Int { jobs(on: serverId).filter { $0.stage == .done }.count }

    /// 0…1 of the songs on a server, a song being sent counted by its bytes.
    func progress(on serverId: UUID) -> Double {
        let mine = jobs(on: serverId)
        guard !mine.isEmpty else { return 0 }
        var have = 0.0
        for job in mine {
            switch job.stage {
            case .done, .failed: have += 1
            case .creating: have += 0.95
            case .sending:
                if let size = job.sizeBytes, size > 0 { have += 0.95 * min(1, Double(sent[job.id] ?? 0) / Double(size)) }
            default: break
            }
        }
        return min(1, have / Double(mine.count))
    }

    // MARK: - Starting

    /// Adds the songs among `picked` (files and folders from the Files app, accessed by the
    /// caller while this runs). Returns how many songs were found.
    @discardableResult
    func add(_ picked: [URL], serverId: UUID) -> Int {
        let found = UploadPicking.songs(in: picked)
        guard !found.isEmpty else { return 0 }
        let batchId = UUID().uuidString
        var rootIds: [Int: String] = [:]
        for index in Set(found.map(\.rootIndex)) {
            guard let bookmark = try? picked[index].bookmarkData() else {
                log.error("no bookmark for a picked item")
                continue
            }
            let id = UUID().uuidString
            roots[id] = bookmark
            rootIds[index] = id
        }
        let now = Date()
        let added = found.compactMap { song -> Job? in
            guard let rootId = rootIds[song.rootIndex] else { return nil }
            return Job(id: UUID().uuidString, batchId: batchId, serverId: serverId, rootId: rootId, relativePath: song.relativePath, fileName: song.fileName, addedAt: now)
        }
        jobs += added
        save()
        advance()
        return added.count
    }

    func retryFailed(on serverId: UUID) {
        for index in jobs.indices where jobs[index].serverId == serverId && jobs[index].stage == .failed {
            jobs[index].failure = nil
            if jobs[index].failedAt != .creating { jobs[index].uploadId = nil }
            jobs[index].stage = jobs[index].failedAt == .creating ? .creating : .waiting
            jobs[index].failedAt = nil
        }
        save()
        advance()
    }

    /// Stops what hasn't been sent; songs already made stay on the server.
    func cancelAll(on serverId: UUID) {
        for job in jobs(on: serverId) where job.stage != .done {
            tasks[job.id]?.cancel()
            tasks[job.id] = nil
            removeCopy(of: job)
        }
        jobs.removeAll { $0.serverId == serverId && $0.stage != .done }
        forgetUnusedRoots()
        save()
    }

    /// Forgets the finished list of a server.
    func clearFinished(on serverId: UUID) {
        jobs.removeAll { $0.serverId == serverId && $0.stage == .done }
        forgetUnusedRoots()
        save()
    }

    /// At launch and after the background session woke the app: picks up what is left.
    func resume() {
        session.getAllTasks { [weak self] running in
            Task { @MainActor [weak self] in
                guard let self else { return }
                for task in running.compactMap({ $0 as? URLSessionUploadTask }) {
                    if let id = task.taskDescription { self.tasks[id] = task }
                }
                // A send whose task is gone (the app was killed and the system dropped it) starts over.
                for index in self.jobs.indices where self.jobs[index].stage == .sending && self.tasks[self.jobs[index].id] == nil {
                    self.jobs[index].stage = .waiting
                }
                self.save()
                self.advance()
            }
        }
    }

    // MARK: - Work

    private func advance() {
        for job in jobs where job.stage == .creating && !working.contains(job.id) {
            Task { await self.create(job.id) }
        }
        var free = Self.parallel - jobs.filter { [.copying, .linking, .sending, .creating].contains($0.stage) }.count
        for index in jobs.indices where free > 0 && jobs[index].stage == .waiting && clientProvider?(jobs[index].serverId) != nil {
            free -= 1
            // Marked here, not in the task, so a second pass can't start it twice.
            jobs[index].stage = .copying
            let id = jobs[index].id
            Task { await self.start(id) }
        }
        save()
    }

    private func index(_ id: String) -> Int? { jobs.firstIndex { $0.id == id } }

    private func update(_ id: String, _ change: (inout Job) -> Void) {
        guard let i = index(id) else { return }
        change(&jobs[i])
        save()
    }

    private func fail(_ id: String, _ error: Error) {
        let message: String
        if let own = error as? OwnAudioError {
            message = OwnAudioSource.sourceError(own).userMessage
        } else if let failure = error as? UploadFailure {
            message = failure.message
        } else {
            message = error.userMessage
        }
        log.error("upload failed: \(String(describing: error), privacy: .public)")
        update(id) {
            $0.failedAt = $0.stage
            $0.stage = .failed
            $0.failure = message
        }
        if let job = jobs.first(where: { $0.id == id }) { removeCopy(of: job) }
        update(id) { $0.localName = nil }
        advance()
    }

    struct UploadFailure: Error {
        let message: String
    }

    /// Copy in, ask for a link, start the send.
    private func start(_ id: String) async {
        guard let job = jobs.first(where: { $0.id == id }), job.stage == .copying else { return }
        do {
            guard let client = clientProvider?(job.serverId) else { throw OwnAudioError.signedOut }
            let (localName, size) = try await copy(job)
            let type = UTType(filenameExtension: (job.fileName as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            update(id) {
                $0.localName = localName
                $0.sizeBytes = size
                $0.contentType = type
                $0.stage = .linking
            }
            let link = try await client.createTrackUpload(filename: job.fileName, contentType: type, sizeBytes: size)
            update(id) {
                $0.uploadId = link.uploadId
                $0.uploadURL = link.url
                $0.uploadMethod = link.method
                $0.uploadHeaders = link.headers
                $0.stage = .sending
            }
            var request = URLRequest(url: link.url)
            request.httpMethod = link.method
            for (key, value) in link.headers { request.setValue(value, forHTTPHeaderField: key) }
            let task = session.uploadTask(with: request, fromFile: directory.appendingPathComponent(localName))
            task.taskDescription = id
            tasks[id] = task
            task.resume()
        } catch {
            fail(id, error)
        }
    }

    /// Reads the picked file through a file coordinator, which brings an iCloud file down
    /// first, into the uploads folder.
    private func copy(_ job: Job) async throws -> (String, Int64) {
        guard let bookmark = roots[job.rootId] else { throw UploadFailure(message: String(localized: "The file is no longer there.")) }
        let directory = directory
        let localName = "\(job.id).\((job.fileName as NSString).pathExtension)"
        return try await Task.detached(priority: .utility) {
            var stale = false
            let root = try URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale)
            let accessing = root.startAccessingSecurityScopedResource()
            defer { if accessing { root.stopAccessingSecurityScopedResource() } }
            var source = job.relativePath.isEmpty ? root : root.appendingPathComponent(job.relativePath)
            // iCloud's `.Name.ext.icloud` stands for `Name.ext`, which the coordinator fetches.
            if source.lastPathComponent != UploadPicking.realName(source.lastPathComponent) {
                source = source.deletingLastPathComponent().appendingPathComponent(UploadPicking.realName(source.lastPathComponent))
            }
            let destination = directory.appendingPathComponent(localName)
            try? FileManager.default.removeItem(at: destination)
            var coordinated: NSError?
            var copyError: Error?
            NSFileCoordinator().coordinate(readingItemAt: source, options: [.withoutChanges], error: &coordinated) { url in
                do { try FileManager.default.copyItem(at: url, to: destination) } catch { copyError = error }
            }
            if let error = coordinated ?? copyError {
                throw UploadFailure(message: String(localized: "Couldn't read the file: \(error.localizedDescription)"))
            }
            let size = (try FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
            guard size > 0 else { throw UploadFailure(message: String(localized: "The file is empty.")) }
            return (localName, size)
        }.value
    }

    /// The file is in storage: make the song.
    private func create(_ id: String) async {
        guard let job = jobs.first(where: { $0.id == id }), job.stage == .creating, let uploadId = job.uploadId,
              !working.contains(id), let client = clientProvider?(job.serverId) else { return }
        working.insert(id)
        defer { working.remove(id) }
        do {
            let trackId = try await client.createTrack(NewTrack(uploadId: uploadId, filename: job.fileName, visibility: nil, path: nil), idempotencyKey: id)
            removeCopy(of: job)
            update(id) {
                $0.trackId = trackId
                $0.localName = nil
                $0.stage = .done
            }
            sent[id] = nil
            madeCount += 1
            forgetUnusedRoots()
            save()
            advance()
        } catch {
            fail(id, error)
        }
    }

    private func finished(_ id: String, status: Int?, error: Error?) {
        tasks[id] = nil
        guard let job = jobs.first(where: { $0.id == id }), job.stage == .sending else { return }
        if let error {
            if (error as NSError).code == NSURLErrorCancelled { return }
            fail(id, error)
        } else if let status, (200..<300).contains(status) {
            update(id) { $0.stage = .creating }
            advance()
        } else {
            fail(id, UploadFailure(message: String(localized: "The storage refused the file (\(status ?? 0)).")))
        }
    }

    private func removeCopy(of job: Job) {
        guard let name = job.localName ?? jobs.first(where: { $0.id == job.id })?.localName else { return }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
    }

    private func forgetUnusedRoots() {
        let used = Set(jobs.filter { $0.stage != .done }.map(\.rootId))
        roots = roots.filter { used.contains($0.key) }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(Saved(jobs: jobs, roots: roots)) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }
}

extension UploadManager: URLSessionTaskDelegate {
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard let id = task.taskDescription else { return }
        Task { @MainActor in self.sent[id] = totalBytesSent }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let id = task.taskDescription else { return }
        let status = (task.response as? HTTPURLResponse)?.statusCode
        Task { @MainActor in self.finished(id, status: status, error: error) }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            self.backgroundCompletion?()
            self.backgroundCompletion = nil
        }
    }
}

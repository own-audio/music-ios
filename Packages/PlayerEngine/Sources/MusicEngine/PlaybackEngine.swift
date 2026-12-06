import AVFoundation
import OSLog
import Foundation
import Observation

/// The music player. Not built on `AVQueuePlayer`: that swaps items reactively on end-of-file,
/// which is exactly the audible gap this engine exists to not have — true gapless needs sample-accurate scheduling ahead of
/// time, which only `AVAudioEngine` + `AVAudioPlayerNode.scheduleFile` gives on this platform.
///
/// Two player nodes (`playerA`/`playerB`), both feeding one mixer, both feeding one shared
/// `AVAudioUnitEQ`:
/// - **Gapless** (default): only the active node is used. The next track is scheduled onto it
///   with `at: nil` — "immediately following whatever's already scheduled" — *before* the
///   current one finishes, so the transition is sample-accurate with zero silence. If the next
///   file isn't downloaded/cached in time (slow network), this degrades to a reactive swap on
///   the other node instead of a hard failure — not silently claimed gapless when it wasn't.
/// - **Crossfade**: the *other* node starts the next track early, at volume 0, while the active
///   node ramps down — true overlap, which chaining on one node cannot do (`AVAudioPlayerNode`
///   only has one volume for its whole output). Mutually exclusive with gapless by construction,
///   matching `PlaybackSettingsStore.crossfadeEnabled`.
///
/// Unlike `AVPlayerItem`/`AVURLAsset`, `AVAudioFile` only reads local files — `TrackFileCache` resolves one (a real download, already-downloaded
/// or into a temp cache) before any file here is ever scheduled.
@Observable
@MainActor
public final class PlaybackEngine {
    public private(set) var currentTrack: Track?
    public private(set) var isPlaying = false
    public private(set) var currentTime: Double = 0
    public private(set) var duration: Double = 0
    public private(set) var errorMessage: String? {
        didSet { if let errorMessage { Logger.playback.error("shown: \(errorMessage, privacy: .public)") } }
    }
    public private(set) var isShuffled = false
    /// Sticky across track/album changes within a session, same as `isShuffled` -- deliberately
    /// not persisted to `UserDefaults` (unlike `PlaybackSettingsStore.crossfadeEnabled`,
    /// a device-audio preference): repeat is a per-listening-session choice, not a standing
    /// preference, and resets to `.off` on a fresh launch.
    public private(set) var repeatMode: RepeatMode = .off
    public private(set) var isLoading = false

    /// Fully client-side countdown; wired in `init` so expiry pauses playback here rather than
    /// making every owner of a `PlaybackEngine` remember to do that wiring itself — same
    /// shape `PlaybackEngine`'s own `sleepTimer` already uses.
    public let sleepTimer = SleepTimer()

    public var volume: Float = 1.0 {
        didSet { applyVolume() }
    }

    public var isMuted: Bool = false {
        didSet { applyVolume() }
    }

    public var hasNextTrack: Bool { queue?.nextTrack != nil }
    public var hasPreviousTrack: Bool { queue?.previousTrack != nil }

    /// How far into a track "previous" restarts it instead of going back a track.
    public static let restartThreshold: Double = 3

    /// Whether "previous" would do anything: go back a track, or restart this one.
    public var canGoBack: Bool { hasPreviousTrack || currentTime > Self.restartThreshold }

    // MARK: Chapters

    /// Chapters by track id, set by the app once it knows them (a concert as one file, a song
    /// per chapter). Kept for the session, so a track played again has them at once.
    public private(set) var chaptersByTrack: [String: [TrackChapter]] = [:]

    /// The playing track's chapters, in order; empty for an ordinary track.
    public var currentChapters: [TrackChapter] {
        currentTrack.flatMap { chaptersByTrack[$0.id] } ?? []
    }

    public var currentChapterIndex: Int? {
        ChapterNavigation.index(in: currentChapters, at: currentTime)
    }

    public var currentChapter: TrackChapter? {
        currentChapterIndex.map { currentChapters[$0] }
    }

    /// Whether "next" would do anything: the next chapter, or the next track.
    public var canSkipForward: Bool {
        hasNextTrack || ChapterNavigation.next(in: currentChapters, at: currentTime) != nil
    }

    /// Chapters for a track, in any order; an empty list removes them.
    public func setChapters(_ chapters: [TrackChapter], forTrackId trackId: String) {
        chaptersByTrack[trackId] = chapters.isEmpty ? nil : chapters.sorted { $0.startSecs < $1.startSecs }
        if currentTrack?.id == trackId { pushNowPlayingInfo() }
    }

    /// Jumps to a chapter of the playing track.
    public func playChapter(at index: Int) async {
        let chapters = currentChapters
        guard chapters.indices.contains(index) else { return }
        await seek(to: chapters[index].startSecs)
        if !isPlaying { resumeAudioOnly() }
    }

    /// The chapter the lock screen last showed, so it is refreshed when the next one begins.
    private var shownChapterIndex: Int?

    /// Every track after the current one, in play order — the queue sheet's list. Empty once
    /// the queue is exhausted or nothing is loaded.
    public var upcomingTracks: [Track] { queue?.upcoming ?? [] }

    /// What has already been played on the way to the current track, in play order — the other
    /// half of a queue anyone can actually look through, rather than only the road ahead.
    public var playedTracks: [Track] { queue?.played ?? [] }

    /// "Track 4 of 12" — where the current track sits in the album, playlist or artist being
    /// played. `nil` for a single track started on its own, which has no list to count against.
    ///
    /// Counted in the *list's* order, not play order: shuffled, the two disagree, and a number
    /// that cannot be found among the rows on screen is worse than no number at all.
    public var trackIndexDisplay: (current: Int, total: Int)? {
        guard let display = queue?.listPositionDisplay, display.total > 1 else { return nil }
        return display
    }

    /// How far through the whole container playback is, summing the durations of the tracks
    /// already played plus the position in this one — the album's answer to
    /// `PlaybackEngine.bookProgressFraction`, and derived the same way.
    ///
    /// `nil` unless every track so far has a known length: a partial sum would draw a bar that
    /// understates the position, which is worse than drawing none.
    public var containerProgressFraction: Double? {
        guard let total = containerDurationSecs, total > 0, let queue else { return nil }
        let before = queue.played.reduce(0.0) { $0 + Double($1.durationSecs ?? 0) }
        return min(max((before + currentTime) / Double(total), 0), 1)
    }

    /// The container's whole length, or `nil` when any track in it has no duration.
    public var containerDurationSecs: Int? {
        guard let queue, queue.tracks.count > 1 else { return nil }
        var total = 0
        for track in queue.tracks {
            guard let seconds = track.durationSecs else { return nil }
            total += seconds
        }
        return total
    }

    /// The active source's own encoded format — `nil` before it's known (right after a load
    /// starts) or once nothing is playing. Drives the player's "FLAC · 44.1 kHz · 16-bit" badge.
    ///
    /// Above 48kHz, the reported `sampleRate` is the session's actual negotiated rate
    /// (`NowPlayingController.sessionSampleRate`, iOS only), not the file's own nominal one —
    /// `updateFormatSnapshot(_:)` already asked the session for it via `preferSampleRate`, and
    /// this is what makes the badge honest when a route (Bluetooth, typically) couldn't honor
    /// that request: it shows what's actually reaching the speaker, not what the file claims.
    public var currentFormat: AudioStreamDecoder.FormatInfo? {
        guard let snapshot = currentFormatSnapshot else { return nil }
        guard snapshot.sampleRate > 48000, let actual = nowPlayingController.sessionSampleRate else {
            return snapshot
        }
        return AudioStreamDecoder.FormatInfo(
            sampleRate: actual, channelCount: snapshot.channelCount,
            bitsPerChannel: snapshot.bitsPerChannel, formatID: snapshot.formatID, bitrate: snapshot.bitrate
        )
    }

    /// How far into the current track has actually been decoded and scheduled, ahead of
    /// `currentTime` — the streaming counterpart to a local file's instantly-available full
    /// length. 0 for an ordinary local-file track (nothing to show separately: the whole file is
    /// already on disk) and once a stream has fully arrived, since nothing is buffered ahead of
    /// what will play that isn't already covered by `duration` itself.
    public var bufferedTime: Double {
        guard streamingTask != nil, !streamingFinishedReceiving,
              let track = currentTrack, let boundary = boundaries.first(where: { $0.trackId == track.id })
        else { return 0 }
        return boundary.trackPositionOffsetSecs + Double(boundary.endFrame - boundary.startFrame) / boundary.sampleRate
    }

    // MARK: - Audio graph

    private let engine = AVAudioEngine()
    private let playerA = AVAudioPlayerNode()
    private let playerB = AVAudioPlayerNode()
    /// One gain stage per player node, for ReplayGain. `AVAudioUnitEQ`'s global gain reaches
    /// +24 dB, where a node's volume stops at 1, so quiet tracks can be raised as well.
    private let gainA = AVAudioUnitEQ(numberOfBands: 0)
    private let gainB = AVAudioUnitEQ(numberOfBands: 0)

    /// The ReplayGain applied to the current track, in dB; 0 when off or untagged.
    public private(set) var appliedGainDb: Double = 0
    private let mixer = AVAudioMixerNode()
    private let eqNode: AVAudioUnitEQ
    private let spectrumAnalyzer = SpectrumAnalyzer()
    private var isSpectrumTapInstalled = false
    /// 32 log-spaced magnitude bands, 0...1, post-EQ (tapped on `mainMixerNode`, downstream of
    /// `eqNode` — a visualizer should react to what's actually audible, curve
    /// included, not the pre-EQ signal). All zero whenever the tap isn't installed
    /// (`setSpectrumEnabled(false)`, or before it's ever been turned on) rather than stale data
    /// from whatever last played.
    public private(set) var spectrum = [Float](repeating: 0, count: SpectrumAnalyzer.bandCount)
    /// Which node is carrying the track actually audible right now — the other is either idle
    /// (gapless mode) or fading out during a crossfade.
    private var activeIsA = true
    private var activeNode: AVAudioPlayerNode { activeIsA ? playerA : playerB }
    /// Converts a streamed track whose format differs from the node's; one per track.
    private var streamConverter: AVAudioConverter?
    private var idleNode: AVAudioPlayerNode { activeIsA ? playerB : playerA }

    /// Sample-accurate boundaries for whatever is chained on the *active* node right now, in
    /// scheduling order — gapless mode's `currentTime` is derived from these plus the node's own
    /// `playerTime`, since `scheduleFile(at: nil)` chaining means the node's own elapsed time
    /// spans every file scheduled on it, not just the one actually audible.
    private struct ScheduledBoundary {
        let trackId: String
        let startFrame: AVAudioFramePosition
        /// `var`, not `let`: a file-based boundary is complete the moment it's created (the
        /// file's own length is already known), but a *streaming* boundary starts at whatever
        /// the first buffer covers and grows as each further buffer is scheduled — `endFrame` is
        /// extended in place rather than appending one boundary per buffer, so `tick()`'s lookup
        /// stays a single, unchanged code path for both cases.
        var endFrame: AVAudioFramePosition
        let sampleRate: Double
        /// The track position (seconds) that this boundary's `startFrame` (node-relative, not
        /// file-relative) corresponds to — 0 except right after a seek, where the node's own
        /// elapsed time restarts at 0 but the *track's* position does not. Without this, playing
        /// after a seek would display "time since the seek" instead of the real position.
        let trackPositionOffsetSecs: Double
    }
    private var boundaries: [ScheduledBoundary] = []

    /// Bumped by every fresh `loadAndPlay` (a manual skip/seek/reactive reload), *before*
    /// `activeNode.stop()` — see that call's own doc comment for why this exists: `stop()`
    /// immediately fires the completion handler of every pending scheduled file it cancels,
    /// including an already-chained gapless prefetch, regardless of `completionCallbackType`.
    /// Each completion closure captures the generation active when it was scheduled and checks
    /// it still matches before treating itself as a real "this track finished playing" signal —
    /// a stale generation means this callback fired only because some *newer* load's `stop()`
    /// cancelled it, not because playback actually completed.
    private var schedulingGeneration: UInt64 = 0

    private var queue: PlayQueue?
    private var isCrossfading = false
    /// The next track's file is being fetched for a crossfade that hasn't started yet.
    private var isPreparingCrossfade = false
    private var tickTask: Task<Void, Never>?
    private var crossfadeTask: Task<Void, Never>?
    private var prefetchNextTask: Task<Void, Never>?
    /// Reset to 0 by `beginPlaybackAfterLoad` (a track that actually starts playing) — counts a
    /// failure to open/stream a track, not a failure to play it once started. Caps
    /// `handleLoadFailure`'s auto-skip so an outage (server down, no network) can't
    /// silently fast-skip an entire queue burning data/battery; it stops and leaves the error
    /// message up once the cap is hit, same as reporting one failure would.
    private var consecutiveLoadFailures = 0
    private static let maxConsecutiveLoadFailures = 3

    /// Offline: only tracks already on the device play, and the rest are passed over without
    /// asking the network. Trying each one would mean a wait and an error per track, and after
    /// three of those the queue stops.
    public var requiresLocalFiles = false

    // MARK: - Streaming

    /// The network fetch for whatever track is currently *streaming* (not yet a local file).
    /// Cancelling this is what stops an abandoned stream's network activity on a skip/seek —
    /// `Task` cancellation propagates into `StreamingTrackSource.stream`'s `for try await` loop
    /// over `URLSession.bytes`, so there is nothing else to tear down by hand.
    private var streamingTask: Task<Void, Never>?
    /// How many frames of the currently-streaming track have been handed to `scheduleBuffer` so
    /// far — the running offset the *next* buffer's `ScheduledBoundary` starts at. Reset to 0 at
    /// the start of every new streaming load; meaningless once the track has fully arrived and
    /// subsequent plays take the ordinary file-based path.
    private var streamingFrameCursor: AVAudioFramePosition = 0
    /// How many scheduled buffers from the current stream have not yet finished *playing* —
    /// distinct from "not yet received": the network can (and normally does) finish well before
    /// playback catches up. Only once this reaches 0 *and* `streamingFinishedReceiving` is true
    /// does the last buffer's own completion mean "this track is over," the streaming analogue
    /// of a file's `scheduleFile` completion.
    private var streamingBuffersPending = 0
    private var streamingFinishedReceiving = false
    /// The current track is streaming and not all of it has arrived: its boundary ends where the
    /// data so far does, not where the track does.
    private var streamStillArriving = false
    /// Frames of the current stream that have finished playing — with `streamingFrameCursor`,
    /// how far ahead of the listener the schedule reaches.
    private var streamingFramesPlayed: AVAudioFramePosition = 0
    /// The stream's own rate, for turning the look-ahead seconds into frames.
    private var streamingSampleRate: Double = 44_100
    /// The stream's network task, parked while the schedule holds enough. Decoded PCM is big
    /// (a stereo hour is over a gigabyte): without this cap an audiobook streamed whole into
    /// memory, and the phone stuttered or killed the app long before the end.
    private var streamRoomWaiter: CheckedContinuation<Void, Never>?
    /// The stream fell behind the listener: the node is held, without changing `isPlaying`,
    /// until enough has arrived to go on without the next gap. Shown as loading.
    public private(set) var isBuffering = false
    /// How much decoded audio is kept scheduled ahead of playback; the fetch waits above this
    /// and goes on again below `streamResumeSecs`.
    static let streamLookaheadSecs: Double = 120
    static let streamResumeSecs: Double = 60
    /// After a stall, what has to be in hand before playing on.
    static let rebufferSecs: Double = 8
    private var lookaheadFrames: AVAudioFramePosition { AVAudioFramePosition(Self.streamLookaheadSecs * streamingSampleRate) }
    private var resumeFetchFrames: AVAudioFramePosition { AVAudioFramePosition(Self.streamResumeSecs * streamingSampleRate) }
    private var rebufferFrames: AVAudioFramePosition { AVAudioFramePosition(Self.rebufferSecs * streamingSampleRate) }
    private var streamFramesAhead: AVAudioFramePosition { streamingFrameCursor - streamingFramesPlayed }
    /// The active source's own encoded format — a streamed track's decoder-reported format
    /// (`StreamingTrackSource.currentFormatInfo()`, via `onFormatKnown`) or a local file's
    /// `AVAudioFile.fileFormat`. Reset to `nil` at the top of every `loadAndPlay`, since it
    /// otherwise briefly reports the outgoing track's format for whatever load path takes a
    /// moment to discover the new one.
    private var currentFormatSnapshot: AudioStreamDecoder.FormatInfo?

    private let fileCache: TrackFileCache
    private let nowPlayingController: NowPlayingController
    private let settingsStore: PlaybackSettingsStore
    private let resumeStore: ResumeStore?
    /// Which album/playlist/artist/genre the current queue came from, if the caller said. Only
    /// used to key `resumeStore` — the engine itself has no concept of a container beyond this.
    public private(set) var currentContainerId: String?
    /// Called before this engine starts audio of its own, so an app with another audio source
    /// can pause it and never play two streams at once.
    public var onWillStartPlaying: (() -> Void)?

    /// Fires when audio for a track starts or resumes, at that position. With
    /// `onPlaybackStopped` this is what scrobbling is built on.
    public var onPlaybackStarted: ((_ track: Track, _ positionSecs: Double) -> Void)?
    /// Fires when audio for a track stops, and why.
    public var onPlaybackStopped: ((_ track: Track, _ positionSecs: Double, _ reason: PlaybackStopReason) -> Void)?
    /// Cover art for the lock screen. Optional; without it Now Playing shows no image.
    public var artworkProvider: (@Sendable (Track) async -> Data?)?

    private var currentArtwork: NowPlayingImage?
    private var artworkTask: Task<Void, Never>?

    public init(
        fileCache: TrackFileCache,
        nowPlayingController: NowPlayingController,
        settingsStore: PlaybackSettingsStore,
        equalizerStore: EqualizerStore,
        resumeStore: ResumeStore? = nil
    ) {
        self.resumeStore = resumeStore
        self.fileCache = fileCache
        self.nowPlayingController = nowPlayingController
        self.settingsStore = settingsStore
        eqNode = AVAudioUnitEQ(numberOfBands: EqBand.count)
        configureEqBands()
        buildGraph()
        wireEqualizer(equalizerStore)
        sleepTimer.onExpire = { [weak self] in self?.pause() }
        settingsStore.onReplayGainModeChanged = { [weak self] in self?.reapplyGain() }
        observeEngineConfigurationChanges()
        #if os(iOS) || os(tvOS)
        observeAudioSessionNotifications()
        #endif
    }

    /// Not iOS-gated, unlike `observeAudioSessionNotifications()` below: `AVAudioEngine`'s own
    /// configuration-change notification exists on both platforms — switching output to a USB
    /// DAC or an AirPlay device fires it.
    /// So does Bluetooth in a car switching to the hands-free profile for a call and back.
    /// The engine stops itself, and the player nodes lose everything scheduled on them, so
    /// restarting the engine alone left the clock running over silence.
    private func observeEngineConfigurationChanges() {
        NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleEngineConfigurationChange()
            }
        }
    }

    private var configurationReloadTask: Task<Void, Never>?
    private var configurationReloads: [Date] = []

    private func handleEngineConfigurationChange() {
        Logger.playback.info("audio configuration changed at \(self.currentTime, format: .fixed(precision: 1), privacy: .public), playing: \(self.isPlaying, privacy: .public)")
        guard currentTrack != nil else { return }
        if isLoading {
            // The load schedules its audio after this; it only needs the engine running.
            if !engine.isRunning, isPlaying { try? engine.start() }
            return
        }
        guard isPlaying else {
            // Paused, the engine stays stopped: a running one renders silence and iOS never
            // suspends the app. The next play loads the song again.
            scheduleLost = true
            return
        }
        // The node has been reset, so the clock can no longer be read from it: the last reading
        // and the time since.
        let position = positionNow()
        let trackId = currentTrack?.id
        stopTicking()
        scheduleLost = true
        // A route change arrives as a burst of these; and loading may change the sample rate,
        // which fires another. A few reloads in a row at most, never a loop.
        let now = Date()
        configurationReloads = configurationReloads.filter { now.timeIntervalSince($0) < 10 } + [now]
        guard configurationReloads.count <= 3 else {
            Logger.playback.error("audio configuration keeps changing; pausing")
            isPlaying = false
            pushNowPlayingInfo()
            closeSpan(atPositionSecs: position, reason: .paused)
            return
        }
        configurationReloadTask?.cancel()
        configurationReloadTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, let self, self.isPlaying,
                  let track = self.currentTrack, track.id == trackId else { return }
            self.cancelInFlightCrossfade()
            await self.loadAndPlay(track: track, seekTo: position)
        }
    }

    // MARK: - Engine idle

    /// How long after a pause the engine keeps running, so a quick resume is instant. After
    /// that it is paused too: a running `AVAudioEngine` renders silence for as long as it runs,
    /// and with the audio background mode the app is then never suspended.
    var idleGraceSecs: Double = 30
    private var idleTask: Task<Void, Never>?

    /// For tests: whether the audio engine itself is running, apart from the player nodes.
    var isAudioEngineRunning: Bool { engine.isRunning }

    /// For tests: what a change of output does to a playing engine — it stops by itself, then
    /// says so.
    func simulateOutputChange() {
        engine.stop()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
    }

    private func scheduleEngineIdle() {
        idleTask?.cancel()
        let grace = idleGraceSecs
        idleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000))
            guard !Task.isCancelled, let self, !self.isPlaying, !self.isLoading else { return }
            self.idleEngineNow()
        }
    }

    /// `pause()`, not `stop()`: the nodes keep what is scheduled on them, so play goes on from
    /// the same sample — a streamed track has no file to schedule again from.
    private func idleEngineNow() {
        idleTask?.cancel()
        idleTask = nil
        guard engine.isRunning else { return }
        Logger.playback.info("engine paused while idle")
        engine.pause()
    }

    private func startEngineIfNeeded() throws {
        idleTask?.cancel()
        idleTask = nil
        guard !engine.isRunning else { return }
        do {
            try nowPlayingController.activateSession()
            try engine.start()
        } catch {
            Logger.playback.error("audio could not start: \(String(describing: error), privacy: .public)")
            throw error
        }
    }

    #if os(iOS) || os(tvOS)
    /// Calls, Siri and unplugged headphones. iOS only: macOS has no audio session.
    private func observeAudioSessionNotifications() {
        // `Notification`/`userInfo` (`[AnyHashable: Any]?`) aren't `Sendable`, and
        // `NotificationCenter`'s observer closure is `@Sendable` — extracting the two plain
        // `UInt`s this needs *inside* that closure and handing only those (genuinely `Sendable`)
        // values into `MainActor.assumeIsolated` is what keeps Swift 6 strict concurrency happy;
        // reading the whole `Notification` inside the isolated block, or hopping through a
        // fresh `Task { @MainActor in }` capturing it, both trip the same "sending non-Sendable
        // value" error on a real iOS build (macOS never compiles this block at all, so neither
        // mistake showed up there).
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
            let optionsValue = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            MainActor.assumeIsolated {
                self?.handleInterruption(typeValue: typeValue, optionsValue: optionsValue)
            }
        }
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let reasonValue = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt else { return }
            MainActor.assumeIsolated {
                self?.handleRouteChange(reasonValue: reasonValue)
            }
        }
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMediaServicesReset()
            }
        }
    }

    /// A phone call, Siri, or another app taking the audio session pauses playback. `.ended`
    /// with `.shouldResume` set resumes it automatically — an interruption that clears itself
    /// (a Siri query that turned out not to need audio, a call declined instantly) shouldn't
    /// leave the listener needing to manually hit play again, matching every other music player
    /// on the platform.
    private func handleInterruption(typeValue: UInt, optionsValue: UInt?) {
        guard let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
        switch type {
        case .began:
            playingBeforeInterruption = isPlaying || playingBeforeInterruption
            configurationReloadTask?.cancel()
            pauseAudioOnly()
            // Stopped, not paused: the notification can come late, with the engine still
            // running, and the song is loaded again on resume anyway.
            idleTask?.cancel()
            idleTask = nil
            engine.stop()
            if currentTrack != nil { scheduleLost = true }
        case .ended:
            let resume = playingBeforeInterruption
            playingBeforeInterruption = false
            guard let optionsValue, resume else { return }
            if AVAudioSession.InterruptionOptions(rawValue: optionsValue).contains(.shouldResume) {
                resumeAudioOnly()
            }
        @unknown default:
            break
        }
    }

    /// Headphones (wired or Bluetooth) being pulled must not continue out loud on the speaker
    /// unannounced — `.oldDeviceUnavailable` is the one route-change reason that means exactly
    /// that, as opposed to e.g. a new AirPlay route connecting, which should keep playing.
    private func handleRouteChange(reasonValue: UInt) {
        guard let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue), reason == .oldDeviceUnavailable else { return }
        pauseAudioOnly()
    }

    /// Paused by an interruption, as opposed to already paused when it came: only the first
    /// goes on by itself when it ends.
    private var playingBeforeInterruption = false

    /// The media server crashed and came back: the session's settings are gone and the engine
    /// is stopped. Paused here; play sets the session up again and loads the song anew.
    private func handleMediaServicesReset() {
        Logger.playback.error("media services were reset")
        configurationReloadTask?.cancel()
        pauseAudioOnly()
        idleTask?.cancel()
        idleTask = nil
        engine.stop()
        nowPlayingController.configureAudioSession()
        if currentTrack != nil { scheduleLost = true }
    }
    #endif

    // MARK: - Graph setup

    private func buildGraph() {
        engine.attach(playerA)
        engine.attach(playerB)
        engine.attach(gainA)
        engine.attach(gainB)
        engine.attach(mixer)
        engine.attach(eqNode)

        engine.connect(playerA, to: gainA, format: nil)
        engine.connect(playerB, to: gainB, format: nil)
        engine.connect(gainA, to: mixer, format: nil)
        engine.connect(gainB, to: mixer, format: nil)
        engine.connect(mixer, to: eqNode, format: nil)
        engine.connect(eqNode, to: engine.mainMixerNode, format: nil)
    }

    /// One `AVAudioUnitEQ` band per `EqBand` frequency, `.parametric` (a peaking filter) with
    /// a moderate Q, using `AVAudioUnitEQ`'s native bands.
    private func configureEqBands() {
        for (index, frequency) in EqBand.standardFrequenciesHz.enumerated() {
            let band = eqNode.bands[index]
            band.filterType = .parametric
            band.frequency = Float(frequency)
            band.bandwidth = Float(1.0 / EqBand.qFactor)
            band.gain = 0
            band.bypass = false
        }
    }

    /// Registers this engine as `EqualizerStore`'s second sink (see that type's own doc comment)
    /// and primes the EQ node with whatever the store already has loaded.
    private func wireEqualizer(_ store: EqualizerStore) {
        store.onSettingsChanged = { [weak self] enabled, preampDb, bandGainsDb in
            self?.applyEqualizerSettings(enabled: enabled, preampDb: preampDb, bandGainsDb: bandGainsDb)
        }
        let current = store.currentSettings()
        applyEqualizerSettings(enabled: current.enabled, preampDb: current.preampDb, bandGainsDb: current.bandGainsDb)
    }

    private func applyEqualizerSettings(enabled: Bool, preampDb: Double, bandGainsDb: [Double]) {
        eqNode.bypass = !enabled
        eqNode.globalGain = Float(preampDb)
        for (index, gainDb) in bandGainsDb.enumerated() where eqNode.bands.indices.contains(index) {
            eqNode.bands[index].gain = Float(gainDb)
        }
    }

    // MARK: - Transport

    public func play(
        tracks: [Track], startTrackId: String? = nil,
        startPositionSecs: Double = 0, containerId: String? = nil
    ) async {
        guard !tracks.isEmpty else { return }
        // Starting something unrelated, not skipping this: `replaced` keeps the two apart.
        if isPlaying { closeSpan(atPositionSecs: currentTime, reason: .replaced) }

        onWillStartPlaying?()
        stopEngineAndClearSchedule()

        var newQueue = PlayQueue(tracks: tracks, startTrackId: startTrackId)
        if isShuffled && startTrackId == nil {
            // Shuffle of a whole container: start anywhere, not always at track 1.
            newQueue.shuffleFromStart()
        } else {
            newQueue.setShuffled(isShuffled)
        }
        queue = newQueue
        currentContainerId = containerId
        errorMessage = nil

        guard let track = newQueue.currentTrack else { return }
        // A resume position only applies to the track it was saved against — starting a
        // container at a *different* track than the one remembered must begin that track at 0,
        // not at the previous track's offset.
        let seekTo = (startTrackId != nil && startTrackId == track.id) ? startPositionSecs : 0
        await loadAndPlay(track: track, seekTo: seekTo)
    }

    public func togglePlayPause() {
        isPlaying ? pauseAudioOnly() : resumeAudioOnly()
    }

    /// Pauses without discarding the queue/schedule — `resumeAudioOnly()`/`togglePlayPause()`
    /// pick up exactly where this left off.
    public func pause() {
        pauseAudioOnly()
    }

    private func pauseAudioOnly() {
        guard isPlaying else { return }
        // Before the nodes stop: a later reload (a change of output while paused) starts here.
        currentTime = positionNow()
        currentTimeReadAt = Date()
        playerA.pause()
        playerB.pause()
        isPlaying = false
        stopTicking()
        saveProgressNow()
        pushNowPlayingInfo()
        closeSpan(atPositionSecs: currentTime, reason: .paused)
        scheduleEngineIdle()
    }

    /// Set when a call, Siri or a change of output (Bluetooth switching profile for a call)
    /// stopped the engine. The nodes come back without what was scheduled on them: `play()`
    /// ran the clock on silence until the next song scheduled something new.
    private(set) var scheduleLost = false

    private func resumeAudioOnly() {
        guard let track = currentTrack, !isPlaying else { return }
        if scheduleLost {
            // The session first: refused, it stays paused rather than loading into silence,
            // or reading the refusal as a broken song and skipping it.
            do { try startEngineIfNeeded() } catch { return }
            let position = currentTime
            Task { [weak self] in
                guard let self, !self.isPlaying, self.currentTrack?.id == track.id else { return }
                self.cancelInFlightCrossfade()
                await self.loadAndPlay(track: track, seekTo: position)
            }
            return
        }
        wireRemoteCommands()
        onWillStartPlaying?()
        // Refused, it stays paused, and play can be tried again.
        do { try startEngineIfNeeded() } catch { return }
        // Mid-stall the node stays held; `resumeAfterBuffering` starts it once there is enough.
        if !isBuffering { activeNode.play() }
        if isCrossfading { idleNode.play() }
        isPlaying = true
        startTicking()
        pushNowPlayingInfo()
        openSpan(atPositionSecs: currentTime)
    }

    public func stop() {
        Logger.playback.info("stop at \(self.currentTime, format: .fixed(precision: 1), privacy: .public)")
        stopEngineAndClearSchedule()
        saveProgressNow()
        closeSpan(atPositionSecs: currentTime, reason: .stopped)
        nowPlayingController.clear()
        idleTask?.cancel()
        idleTask = nil
        engine.stop()
        nowPlayingController.deactivateSession()

        currentTrack = nil
        duration = 0
        currentTime = 0
        queue = nil
        artworkTask?.cancel()
        currentArtwork = nil
    }

    private func stopEngineAndClearSchedule() {
        configurationReloadTask?.cancel()
        // Bumped *before* the `stop()` calls, for exactly the reason `loadAndPlay` documents at
        // its own `stop()`: stopping a node immediately fires the completion handler of every
        // file still pending on it, and those handlers only stand down if the generation they
        // captured is stale.
        //
        // `loadAndPlay` had this guard; this shared teardown did not — and it runs *first* in
        // `play(tracks:)`, before `loadAndPlay` gets a chance to bump. So every pending segment
        // of the outgoing track (the playing one, plus the gapless prefetch already chained
        // behind it) came back as a genuine "track finished", each `Task { @MainActor }`-hopped
        // to land *after* the new queue was installed, and each advancing it one more step.
        // Tapping the first track of an album started playback several tracks in.
        schedulingGeneration += 1

        playerA.stop()
        playerB.stop()
        isPlaying = false
        isCrossfading = false
        isPreparingCrossfade = false
        activeIsA = true
        boundaries = []
        stopTicking()
        crossfadeTask?.cancel()
        prefetchNextTask?.cancel()
        streamingTask?.cancel()
        isBuffering = false
        resumeStreamRoomWaiter()
    }

    /// Deliberately ignores `repeatMode` -- a manual skip always moves one literal position
    /// forward, or does nothing at the true end of the queue. Repeat only governs what happens
    /// when a track finishes *on its own* (`handleActiveNodeConsumedSegment`, and the prefetch/
    /// crossfade lookaheads that prepare for it); letting `.one` hijack a deliberate Next would
    /// trap a listener on the current track until they changed the mode first.
    public func next() {
        // Inside a concert, next is the next song of it; past its last one, the next track.
        if let start = ChapterNavigation.next(in: currentChapters, at: currentTime) {
            Task { await seek(to: start) }
            return
        }
        guard var queue, let nextTrack = queue.nextTrack else {
            Logger.playback.info("next: nothing after this")
            return
        }
        cancelInFlightCrossfade()
        closeSpan(atPositionSecs: currentTime, reason: .skipped)
        queue.advance()
        self.queue = queue
        Task { await loadAndPlay(track: nextTrack) }
    }

    public func previous() {
        if let start = ChapterNavigation.previous(in: currentChapters, at: currentTime, restartThreshold: Self.restartThreshold) {
            Task { await seek(to: start) }
            return
        }
        // Restart-the-current-track-if-more-than-a-few-seconds-in is the universal music-player
        // convention (same reasoning a CD player's "previous" button has always used) — a
        // listener hitting previous three seconds into a song wants the *previous* song, not to
        // restart this one, but ten seconds in they usually want this one restarted.
        if currentTime > Self.restartThreshold {
            Task { await seek(to: 0) }
            return
        }
        guard var queue, let previousTrack = queue.previousTrack else {
            Logger.playback.info("previous: nothing before this")
            return
        }
        cancelInFlightCrossfade()
        closeSpan(atPositionSecs: currentTime, reason: .skipped)
        queue.goToPrevious()
        self.queue = queue
        Task { await loadAndPlay(track: previousTrack) }
    }

    /// A manual skip that lands mid-crossfade must not race the fade task's own completion —
    /// both would otherwise try to set `currentTrack`/`queue`/`boundaries` around the same time.
    /// `loadAndPlay`'s own `activeNode.stop()` already handles stopping whichever node the fade
    /// had going; this only needs to stop the *other* one and drop the in-flight fade itself.
    private func cancelInFlightCrossfade() {
        if isPreparingCrossfade {
            crossfadeTask?.cancel()
            isPreparingCrossfade = false
        }
        guard isCrossfading else { return }
        crossfadeTask?.cancel()
        isCrossfading = false
        // The outgoing track, which is the idle node once the fade has begun.
        idleNode.stop()
        applyVolume()
    }

    public func setShuffled(_ shuffled: Bool) {
        isShuffled = shuffled
        queue?.setShuffled(shuffled)
        nextChanged()
    }

    public func setRepeatMode(_ mode: RepeatMode) {
        repeatMode = mode
        nextChanged()
    }

    // MARK: - Editing the queue

    /// "Play Next": right after the current track. With nothing loaded, the caller plays them
    /// instead.
    public func playNext(_ tracks: [Track]) {
        guard queue != nil else { return }
        queue?.insertNext(tracks)
        nextChanged()
    }

    /// "Add to Queue": at the end.
    public func addToQueue(_ tracks: [Track]) {
        guard queue != nil else { return }
        queue?.append(tracks)
        nextChanged()
    }

    /// The queue sheet's drag, in `upcomingTracks` offsets.
    public func moveUpcoming(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        queue?.moveUpcoming(fromOffsets: offsets, toOffset: destination)
        nextChanged()
    }

    /// The queue sheet's swipe, in `upcomingTracks` offsets.
    public func removeUpcoming(atOffsets offsets: IndexSet) {
        queue?.removeUpcoming(atOffsets: offsets)
        nextChanged()
    }

    /// The track after this one may have changed. In gapless mode the old one can already be
    /// chained onto the node, which can't drop a single scheduled file: the current track is
    /// scheduled again from where it is, and that chains the new next one. Before this, a
    /// shuffle or repeat change after the chain was made played the old next track anyway.
    private func nextChanged() {
        guard currentTrack != nil else { return }
        if settingsStore.crossfadeEnabled {
            prefetchNextTrackForCrossfade()
            return
        }
        let expected = queue?.trackAfterCurrent(repeatMode: repeatMode)?.id
        if boundaries.count > 1 {
            guard boundaries[1].trackId != expected else { return }
            // A new queue can follow at once (a new album sets shuffle first): only the track
            // and schedule this was decided for get scheduled again.
            let trackId = currentTrack?.id
            let generation = schedulingGeneration
            Task {
                guard currentTrack?.id == trackId, schedulingGeneration == generation else { return }
                await rescheduleRemainder()
            }
        } else {
            schedulePrefetchAndChainNext()
        }
    }

    /// Schedules what is left of the current track again, alone, from where it is, so that a
    /// changed next track can be chained after it. Only the node's schedule changes: the
    /// position, the playing state, the format shown and the listening report stay as they
    /// are. This used to be a seek to the current position, which reloads the track: the
    /// position jumped back to the last tick, a paused player started and paused again, and a
    /// stop and a start were reported -- every shuffle or repeat tap made the player flicker.
    private func rescheduleRemainder() async {
        guard let track = currentTrack, let boundary = boundaries.first(where: { $0.trackId == track.id }) else { return }
        // The node's own clock where it runs; `currentTime` moves only four times a second, and
        // a paused node has no clock, so paused it is the position the screen shows.
        var positionSecs = currentTime
        if let frames = elapsedFrames(of: activeNode) {
            positionSecs = boundary.trackPositionOffsetSecs + max(0, Double(frames - boundary.startFrame) / boundary.sampleRate)
        }
        let generation = schedulingGeneration
        let url = await fileCache.existingLocalURL(trackId: track.id)
        // A newer load while the cache answered owns the node now.
        guard schedulingGeneration == generation, currentTrack?.id == track.id else { return }
        guard let url, let file = try? AVAudioFile(forReading: url) else {
            // Not yet a file on the device: the reload it always was.
            await seek(to: positionSecs)
            return
        }
        let startFrame = AVAudioFramePosition(positionSecs * file.processingFormat.sampleRate)
        let remaining = file.length - startFrame
        // At the very end: the track finishes and its end loads whatever comes next.
        guard remaining > 0 else { return }

        // Bumped before `stop()`, which fires the completion of every file it cancels.
        schedulingGeneration += 1
        let newGeneration = schedulingGeneration
        activeNode.stop()
        boundaries = []
        activeNode.scheduleSegment(
            file, startingFrame: startFrame, frameCount: AVAudioFrameCount(remaining), at: nil,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.schedulingGeneration == newGeneration else { return }
                self.handleActiveNodeConsumedSegment()
            }
        }
        boundaries = [ScheduledBoundary(
            trackId: track.id, startFrame: 0, endFrame: remaining,
            sampleRate: file.processingFormat.sampleRate, trackPositionOffsetSecs: positionSecs
        )]
        if isPlaying { activeNode.play() }
        schedulePrefetchAndChainNext()
    }

    /// Installs or removes the real-time tap driving `spectrum` — never left running
    /// unconditionally, since a tap callback firing ~40 times a second for as long as anything
    /// is playing is real, avoidable CPU/battery cost — turn it on only while a visualizer is
    /// on screen.
    public func setSpectrumEnabled(_ enabled: Bool) {
        guard enabled != isSpectrumTapInstalled else { return }
        isSpectrumTapInstalled = enabled
        if enabled {
            // `analyzer` is captured as a plain local here, resolved once while this method
            // itself is still running on the main actor — the tap callback below then closes
            // over that local `Sendable` reference, not `self.spectrumAnalyzer`.
            //
            // `boxedSelf` (`Unmanaged`, not `[weak self]`) avoids putting a MainActor-typed
            // reference in the closure's captures at all. Unretained is safe here specifically
            // because this engine is a long-lived, effectively-singleton instance for the app's
            // lifetime — never deallocated mid-callback.
            //
            // The explicit `@Sendable (...) -> Void` type annotation on `tapBlock` below is
            // load-bearing, not decorative: a closure *literal* written inline inside a
            // `@MainActor` method — this one — defaults to inheriting that method's own
            // main-actor isolation from its lexical context, regardless of what it captures or
            // doesn't. That inherited isolation is invisible at the call site (no compile
            // error — `installTap`'s parameter type is plain/non-isolated, so the mismatch
            // isn't caught statically) but real at runtime: every invocation from CoreAudio's
            // audio-render thread trapped at entry, before a single line of the closure's own
            // body ran (`swift_task_checkIsolatedSwift` / SIGTRAP), reproduced live against
            // several different closure bodies and confirmed via this app's own crash logs.
            // Giving the closure an explicit `@Sendable` type forces it to be considered
            // non-isolated from the moment it's created, breaking that inheritance regardless
            // of where it's lexically written.
            let analyzer = spectrumAnalyzer
            let boxedSelf = Unmanaged.passUnretained(self)
            let tapBlock: @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void = { buffer, _ in
                guard let bands = analyzer.magnitudes(from: buffer) else { return }
                // Plain GCD, not `Task { @MainActor in }` — the latter, even called from a
                // closure that's genuinely non-isolated, also crashed here (same trap, same
                // symbol): CoreAudio's tap delivers on its own `RealtimeMessenger` dispatch
                // queue, which apparently doesn't satisfy whatever Swift's Task executor-
                // checking machinery expects when hopping from there. `DispatchQueue.main`
                // unconditionally *is* the main actor's executor, so `assumeIsolated` inside an
                // `.async` onto it is a real guarantee, not a hope.
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        boxedSelf.takeUnretainedValue().spectrum = bands
                    }
                }
            }
            // `format: nil` — the tap then uses the bus's own native output format internally,
            // without this call separately querying `mainMixerNode.outputFormat(forBus:)` first.
            // That explicit query is gone on purpose: a user-reported crash (later confirmed via
            // its own crash log — `AURemoteIO::Cleanup` / an RPC timeout inside
            // `-[AVAudioNode outputFormatForBus:]`, right as a track finished) traces through
            // this exact call. Bisection had already shown a *related* CoreAudio teardown crash
            // reproduces even on code from before any of this tap's own work, so this doesn't
            // claim to be a full fix for that underlying engine-teardown race — only that this
            // call was one avoidable way of poking at the same fragile surface, needlessly:
            // `installTap` never required querying the format up front.
            engine.mainMixerNode.installTap(onBus: 0, bufferSize: 1024, format: nil, block: tapBlock)
        } else {
            engine.mainMixerNode.removeTap(onBus: 0)
            spectrum = [Float](repeating: 0, count: SpectrumAnalyzer.bandCount)
        }
    }

    /// Jumps directly to a track already in the queue — the queue sheet's tap-to-jump. Does
    /// nothing if `trackId` isn't in the current queue (a stale tap after the queue changed
    /// underneath the sheet).
    public func jump(toTrackId trackId: String) {
        guard var queue, queue.jumpTo(trackId: trackId) != nil, let track = queue.currentTrack else { return }
        cancelInFlightCrossfade()
        closeSpan(atPositionSecs: currentTime, reason: .skipped)
        self.queue = queue
        Task { await loadAndPlay(track: track) }
    }

    public func seek(to seconds: Double) async {
        guard let track = currentTrack else { return }
        let clamped = min(max(seconds, 0), duration)
        let wasPlaying = isPlaying
        cancelInFlightCrossfade()
        // Scrubbing within a track says nothing about liking or skipping it.
        closeSpan(atPositionSecs: currentTime)
        await loadAndPlay(track: track, seekTo: clamped)
        if !wasPlaying { pauseAudioOnly() }
    }

    /// Sets `node`'s gain stage for `track` under the current ReplayGain mode.
    private func applyGain(for track: Track, on node: AVAudioPlayerNode) {
        let db = ReplayGainCalculator.gainDb(for: track.replayGain, mode: settingsStore.replayGainMode)
        (node === playerA ? gainA : gainB).globalGain = Float(db)
        if node === activeNode || isCrossfading { appliedGainDb = db }
    }

    /// For a change of ReplayGain mode while playing.
    private func reapplyGain() {
        guard let track = currentTrack else { return }
        applyGain(for: track, on: activeNode)
    }

    private func applyVolume() {
        let effective = isMuted ? 0 : volume
        playerA.volume = effective
        playerB.volume = effective
    }

    // MARK: - File loading

    private func loadAndPlay(track: Track, seekTo: Double = 0) async {
        Logger.playback.info("load \(track.id, privacy: .public) at \(seekTo, format: .fixed(precision: 1), privacy: .public)")
        scheduleLost = false
        // Whatever was being fetched to follow the previous schedule no longer follows anything.
        prefetchNextTask?.cancel()
        prefetchNextTask = nil
        crossfadeStartTask?.cancel()
        crossfadeStartTask = nil
        streamStillArriving = false
        if requiresLocalFiles, await fileCache.existingLocalURL(trackId: track.id) == nil {
            await playNextLocalTrack()
            return
        }
        applyGain(for: track, on: activeNode)
        // A seek within the song playing keeps what is shown of it — its format, artwork and
        // the length read from its file — so the player doesn't flash as it reloads; "loading"
        // only while the file still has to arrive.
        let seekingWithin = seekTo > 0 && currentTrack?.id == track.id
        if !seekingWithin {
            currentTrack = track
            duration = Double(track.durationSecs ?? 0)
            currentFormatSnapshot = nil
            loadArtwork(track: track)
        }
        currentTime = seekTo
        isLoading = seekingWithin ? await fileCache.existingLocalURL(trackId: track.id) == nil : true
        streamingTask?.cancel()
        streamingTask = nil
        // Whatever the cancelled stream still reports belongs to a schedule that is gone.
        schedulingGeneration += 1
        isBuffering = false
        resumeStreamRoomWaiter()

        // A track with no local copy yet streams instead of waiting on a full download.
        // Seeking always uses the file path below: `StreamingTrackSource` can't seek yet, so
        // scrubbing before a track has fully arrived waits for the full download.
        if seekTo == 0, await fileCache.existingLocalURL(trackId: track.id) == nil {
            await loadAndPlayStreaming(track: track)
            return
        }

        defer { isLoading = false }

        do {
            let url = try await fileCache.localURL(trackId: track.id)
            let file = try AVAudioFile(forReading: url)
            updateFormatSnapshot(Self.formatInfo(from: file.fileFormat))
            adoptDurationFromFile(file)

            try startEngineIfNeeded()

            // A fresh load (not a seek) always restarts the active node's own schedule —
            // `scheduleFile`'s `at: nil` only chains cleanly onto a schedule this engine itself
            // built; a stale one from a previous track must not linger underneath a new load.
            //
            // Bumped *before* `stop()`: stopping a node immediately fires the completion handler
            // of every pending file it cancels (including an already-chained gapless prefetch),
            // regardless of `completionCallbackType` — without this generation check, that stale
            // "completion" would call `handleActiveNodeConsumedSegment()` as if the track had
            // really finished, advancing the queue an extra, spurious step on every manual skip.
            schedulingGeneration += 1
            let generation = schedulingGeneration
            activeNode.stop()
            boundaries = []

            var startFrame = seekTo > 0 ? AVAudioFramePosition(seekTo * file.processingFormat.sampleRate) : 0
            // A saved position at or past the end of the file — the server's recorded duration
            // runs a little longer than the decoded audio, or the track was last played to the
            // end — used to go negative here and trap converting to the unsigned frame count.
            // Starting over is what a listener expects from a track they already finished.
            if startFrame >= file.length { startFrame = 0 }
            let startSecs = startFrame > 0 ? seekTo : 0
            currentTime = startSecs
            if startFrame > 0 {
                let remaining = AVAudioFrameCount(file.length - startFrame)
                activeNode.scheduleSegment(
                    file, startingFrame: startFrame, frameCount: remaining, at: nil,
                    completionCallbackType: .dataPlayedBack
                ) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.schedulingGeneration == generation else { return }
                        self.handleActiveNodeConsumedSegment()
                    }
                }
            } else {
                activeNode.scheduleFile(file, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.schedulingGeneration == generation else { return }
                        self.handleActiveNodeConsumedSegment()
                    }
                }
            }
            boundaries.append(ScheduledBoundary(
                trackId: track.id, startFrame: 0, endFrame: file.length - startFrame,
                sampleRate: file.processingFormat.sampleRate, trackPositionOffsetSecs: startSecs
            ))

            beginPlaybackAfterLoad(seekTo: startSecs)
            // The whole file is scheduled: the next one can be fetched to follow it, as the
            // streaming path does once its last byte arrives (a load cancels any earlier fetch).
            if settingsStore.crossfadeEnabled {
                prefetchNextTrackForCrossfade()
            } else {
                schedulePrefetchAndChainNext()
            }
        } catch {
            handleLoadFailure(loc("Could not load this track."))
        }
    }

    /// Moves through the queue to the next track that is on the device. With none left, stops
    /// and says why.
    private func playNextLocalTrack() async {
        guard var queue else { return }
        while let candidate = queue.advance() {
            if await fileCache.existingLocalURL(trackId: candidate.id) != nil {
                self.queue = queue
                await loadAndPlay(track: candidate)
                return
            }
        }
        stop()
        errorMessage = loc("Offline, and none of the songs left in the queue are downloaded.")
    }

    /// Whether to fetch `track` ahead of time: not offline unless it is already on the device.
    private func shouldPrefetch(_ track: Track) async -> Bool {
        guard requiresLocalFiles else { return true }
        return await fileCache.existingLocalURL(trackId: track.id) != nil
    }

    /// The "start audible playback" sequence every load path (file, streamed, and the ALAC
    /// fallback-to-file) ends with once *something* has been scheduled on `activeNode` — pulled
    /// out once it needed to run from three places rather than one.
    private func beginPlaybackAfterLoad(seekTo: Double) {
        wireRemoteCommands()
        onWillStartPlaying?()
        activeNode.play()
        isPlaying = true
        isLoading = false
        errorMessage = nil
        consecutiveLoadFailures = 0
        startTicking()
        pushNowPlayingInfo()
        openSpan(atPositionSecs: seekTo)
    }

    /// One track could not be opened or streamed — reported live: this used to just set
    /// `errorMessage` and stop, leaving playback stuck on the failed track (the transport still
    /// showing "Pause," since nothing here touched `isPlaying`) until the listener noticed and
    /// intervened by hand. Real players treat one bad track as something to skip past, not a
    /// reason to stop the queue — this does the same, capped by `consecutiveLoadFailures` so a
    /// genuine outage stops and reports itself instead of fast-skipping silently through
    /// everything left in the queue.
    private func handleLoadFailure(_ message: String) {
        errorMessage = message
        isLoading = false
        consecutiveLoadFailures += 1
        guard consecutiveLoadFailures <= Self.maxConsecutiveLoadFailures, queue?.nextTrack != nil else { return }
        next()
    }

    // MARK: - Streaming playback

    /// The streaming counterpart to the file-based path above — schedules `AVAudioPCMBuffer`s
    /// onto the active node as `TrackFileCache.stream` decodes them, instead of waiting for
    /// `AVAudioFile` to open a complete local file. Falls back to the ordinary file path for the
    /// one case that cannot stream at all
    /// (`StreamingTrackSource.FallbackToLocalPlaybackRequired` — M4A/ALAC with a trailing `moov`
    /// atom).
    ///
    /// Gapless chaining to the *next* track does not start until this one has fully arrived —
    /// `finishStreamingReceiving` is what calls `schedulePrefetchAndChainNext`/
    /// `prefetchNextTrackForCrossfade`, the same two functions the file path already used, so
    /// chaining onto a streamed boundary needs no special-casing there: it only ever reads
    /// `boundaries.last`, which this path keeps correctly extended as buffers arrive. A track
    /// that reaches its own end before its stream has finished arriving degrades to the same
    /// reactive-load gap `handleActiveNodeConsumedSegment()` already falls back to when a
    /// gapless prefetch loses the race — not a new failure mode, the existing one reached from a
    /// new direction.
    private func loadAndPlayStreaming(track: Track) async {
        schedulingGeneration += 1
        let generation = schedulingGeneration
        activeNode.stop()
        boundaries = []
        streamingFrameCursor = 0
        streamingFramesPlayed = 0
        streamingBuffersPending = 0
        streamingFinishedReceiving = false
        streamStillArriving = true
        streamConverter = nil
        isBuffering = false
        resumeStreamRoomWaiter()

        try? startEngineIfNeeded()

        streamingTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.fileCache.stream(trackId: track.id, onBuffer: { [weak self] decoded in
                    guard let self else { return }
                    await MainActor.run {
                        guard self.schedulingGeneration == generation else { return }
                        self.scheduleStreamedBuffer(decoded, trackId: track.id, generation: generation)
                    }
                    // The network only runs ahead so far: back-pressure through to `URLSession.bytes`.
                    await self.waitForStreamRoom(generation: generation)
                }, onFormatKnown: { [weak self] format in
                    guard let self else { return }
                    await MainActor.run {
                        guard self.schedulingGeneration == generation else { return }
                        self.updateFormatSnapshot(format)
                    }
                })
                guard self.schedulingGeneration == generation else { return }
                self.finishStreamingReceiving(generation: generation)
            } catch let fallback as StreamingTrackSource.FallbackToLocalPlaybackRequired {
                guard self.schedulingGeneration == generation else { return }
                self.switchToLocalFile(fallback.localURL, track: track, generation: generation)
            } catch is CancellationError {
                // A newer load or a stop cancelled this task — every state mutation this task's
                // own work could still make is already behind the same generation check, so
                // there is nothing left to undo here.
            } catch {
                // Cancelled mid-download, URLSession says so with its own error, not a
                // CancellationError. Taken for a failure, a seek (which cancels the stream to
                // play from the file) skipped to the next song.
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
                guard self.schedulingGeneration == generation else { return }
                // The cause goes to the log, not only to the sofa. Swallowing it meant a track
                // that would not play left no trace at all, and finding out why took pulling
                // the bytes out of the server by hand.
                Logger.playback.error("streaming \(track.id, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                self.handleLoadFailure(loc("Could not play this track."))
            }
        }
    }

    /// Schedules one decoded buffer and extends the current track's `ScheduledBoundary` to cover
    /// it — the first call also starts audible playback, exactly like the file path's own single
    /// `scheduleFile`/`scheduleSegment` call did, just spread over however many buffers a track
    /// takes to arrive instead of one.
    private func scheduleStreamedBuffer(_ decoded: AudioStreamDecoder.DecodedBuffer, trackId: String, generation: UInt64) {
        guard let buffer = conformed(decoded.buffer) else { return }
        let frameLength = AVAudioFramePosition(buffer.frameLength)
        guard frameLength > 0 else { return }
        let startFrame = streamingFrameCursor
        streamingFrameCursor += frameLength
        streamingBuffersPending += 1
        streamingSampleRate = buffer.format.sampleRate

        activeNode.scheduleBuffer(buffer, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.schedulingGeneration == generation else { return }
                self.handleStreamedBufferConsumed(frames: frameLength, generation: generation)
            }
        }
        if isBuffering, streamFramesAhead >= rebufferFrames { resumeAfterBuffering() }

        if boundaries.isEmpty {
            boundaries = [ScheduledBoundary(
                trackId: trackId, startFrame: startFrame, endFrame: streamingFrameCursor,
                sampleRate: buffer.format.sampleRate, trackPositionOffsetSecs: 0
            )]
            beginPlaybackAfterLoad(seekTo: 0)
        } else {
            boundaries[0].endFrame = streamingFrameCursor
        }
    }

    /// The buffer in the format the player node is connected with. `scheduleFile` converts by
    /// itself; `scheduleBuffer` raises an exception instead — a 22 kHz mono FLAC streamed into a
    /// node connected for 48 kHz stereo took the app down.
    private func conformed(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let target = activeNode.outputFormat(forBus: 0)
        if buffer.format == target { return buffer }
        if streamConverter?.inputFormat != buffer.format || streamConverter?.outputFormat != target {
            streamConverter = AVAudioConverter(from: buffer.format, to: target)
        }
        guard let converter = streamConverter else { return nil }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        // `.noDataNow`, not `.endOfStream`: the converter keeps its resampling state from one
        // buffer to the next, so the joins stay seamless.
        converter.convert(to: out, error: &error) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        return error == nil ? out : nil
    }

    /// A streamed buffer finished *playing* (as opposed to finished arriving, which
    /// `finishStreamingReceiving` tracks separately) — only once both are true does the track
    /// actually end, the streaming analogue of a file's single `scheduleFile` completion.
    private func handleStreamedBufferConsumed(frames: AVAudioFramePosition, generation: UInt64) {
        streamingBuffersPending -= 1
        streamingFramesPlayed += frames
        if streamFramesAhead <= resumeFetchFrames { resumeStreamRoomWaiter() }
        if streamingFinishedReceiving {
            if streamingBuffersPending <= 0 { handleActiveNodeConsumedSegment() }
            return
        }
        // The listener caught up with the network: hold here rather than stutter through the
        // rest, and go on once `rebufferSecs` are in hand again.
        if streamingBuffersPending <= 0, isPlaying, !isBuffering {
            Logger.playback.info("stream fell behind at \(self.currentTime, format: .fixed(precision: 1), privacy: .public); buffering")
            isBuffering = true
            activeNode.pause()
        }
    }

    /// Lets the stream's network task go on; called whenever the schedule has room again or the
    /// stream it was feeding is over.
    private func resumeStreamRoomWaiter() {
        streamRoomWaiter?.resume()
        streamRoomWaiter = nil
    }

    /// Parks the stream's task while more than `streamLookaheadSecs` are scheduled and unplayed.
    /// Returns at once for a stream that is no longer the current one.
    private func waitForStreamRoom(generation: UInt64) async {
        while schedulingGeneration == generation, streamFramesAhead > lookaheadFrames {
            await withCheckedContinuation { streamRoomWaiter = $0 }
        }
    }

    private func resumeAfterBuffering() {
        isBuffering = false
        if isPlaying { activeNode.play() }
    }

    /// The network side of the current track is done — every byte has arrived and been decoded
    /// and scheduled, though not necessarily *played* yet. This is the streaming equivalent of
    /// the moment the file path's `loadAndPlay` finishes its single scheduling call, so it is
    /// what starts next-track prefetching, exactly as the file path already did at that point.
    private func finishStreamingReceiving(generation: UInt64) {
        streamingFinishedReceiving = true
        streamStillArriving = false
        resumeStreamRoomWaiter()
        if isBuffering { resumeAfterBuffering() }
        adoptDurationFromStream()
        if streamingBuffersPending <= 0 {
            // Every scheduled buffer already finished playing before the network finished
            // delivering the rest — a short track well ahead of a slow tail, or a fast
            // connection outrunning real-time playback for a short enough clip. There is no
            // further buffer-completion callback coming to notice the track is over, so this
            // checks directly instead of waiting for one that will never arrive.
            handleActiveNodeConsumedSegment()
            return
        }
        if settingsStore.crossfadeEnabled {
            prefetchNextTrackForCrossfade()
        } else {
            schedulePrefetchAndChainNext()
        }
    }

    /// The length the server failed to record, taken from the audio itself.
    ///
    /// A track whose `duration_secs` never got extracted on upload left the scrub bar showing a
    /// full-width nothing and "-0:00" however long the song was, and made a playlist's total
    /// length unknowable — two thirds of a real library here. The file on disk has always known
    /// the answer. Only ever fills a gap: a duration the server does send is left alone, since
    /// it is what every other screen and the server's own progress maths already agree on.
    private func adoptDurationFromFile(_ file: AVAudioFile) {
        guard duration <= 0 else { return }
        let rate = file.fileFormat.sampleRate
        guard rate > 0, file.length > 0 else { return }
        duration = Double(file.length) / rate
    }

    /// The same gap again, for a track that arrived by being chained onto the one before it:
    /// its boundary was measured off the prefetched file and carries the frame count.
    private func adoptDurationFromBoundary(_ boundary: ScheduledBoundary) {
        guard duration <= 0, boundary.sampleRate > 0 else { return }
        let frames = boundary.endFrame - boundary.startFrame
        guard frames > 0 else { return }
        duration = Double(frames) / boundary.sampleRate
    }

    /// The same gap, filled for a track played straight off the network: once the last buffer
    /// has been decoded, the frames counted so far *are* the whole track.
    private func adoptDurationFromStream() {
        guard duration <= 0, streamingFrameCursor > 0,
              let rate = currentFormatSnapshot?.sampleRate, rate > 0
        else { return }
        duration = Double(streamingFrameCursor) / rate
    }

    /// The ALAC/M4A trailing-`moov` case: `StreamingTrackSource` could not parse the format
    /// progressively at all, and instead fully downloaded the track through the ordinary
    /// `TrackFileCache` cache (see `StreamingTrackSource.FallbackToLocalPlaybackRequired`'s
    /// own doc comment). By the time this runs, the file is already complete on disk — this is
    /// the same one-`scheduleFile`-call shape `loadAndPlay`'s own file branch uses, just entered
    /// from a different starting point.
    private func switchToLocalFile(_ url: URL, track: Track, generation: UInt64) {
        streamStillArriving = false
        isBuffering = false
        guard let file = try? AVAudioFile(forReading: url) else {
            handleLoadFailure(loc("Could not load this track."))
            return
        }
        updateFormatSnapshot(Self.formatInfo(from: file.fileFormat))

        schedulingGeneration += 1
        let newGeneration = schedulingGeneration
        activeNode.stop()
        boundaries = []

        activeNode.scheduleFile(file, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.schedulingGeneration == newGeneration else { return }
                self.handleActiveNodeConsumedSegment()
            }
        }
        boundaries.append(ScheduledBoundary(
            trackId: track.id, startFrame: 0, endFrame: file.length,
            sampleRate: file.processingFormat.sampleRate, trackPositionOffsetSecs: 0
        ))

        beginPlaybackAfterLoad(seekTo: 0)

        if settingsStore.crossfadeEnabled {
            prefetchNextTrackForCrossfade()
        } else {
            schedulePrefetchAndChainNext()
        }
    }

    /// Crossfade mode's analogue to `schedulePrefetchAndChainNext()` below — that one chains the
    /// next file directly onto the active node's own schedule, which only gapless mode can do (a
    /// crossfade needs the *other*, currently-idle node, started at a precise moment inside
    /// `beginCrossfade()`, not chained ahead of time). This only warms `fileCache`'s download,
    /// called as early as `loadAndPlay` itself instead of waiting until `beginCrossfade()` fires
    /// with just `fadeDurationSecs` (1-12s, default 4s) of real time left on the outgoing track —
    /// by the time `beginCrossfade()` calls `fileCache.localURL`, it's a cache hit (or already
    /// well into the same in-flight download it can just join) instead of racing a fresh
    /// download/decode against the fade window.
    private func prefetchNextTrackForCrossfade() {
        prefetchNextTask?.cancel()
        guard let next = queue?.trackAfterCurrent(repeatMode: repeatMode) else { return }
        prefetchNextTask = Task {
            guard await shouldPrefetch(next) else { return }
            await fileCache.prefetch(trackId: next.id)
        }
    }

    /// Gapless mode only — resolves and schedules the *next* track onto the active node's
    /// existing schedule ahead of time, so `scheduleFile(at: nil)` lands it sample-accurately
    /// right after the current one with no gap. Best-effort: if the network is slow enough that
    /// this hasn't finished by the time the current track ends, `handleActiveNodeConsumedSegment`
    /// falls back to a reactive load instead — a real (if rare) gap, not a crash or silent stall.
    private func schedulePrefetchAndChainNext() {
        prefetchNextTask?.cancel()
        guard let next = queue?.trackAfterCurrent(repeatMode: repeatMode) else { return }
        // The schedule this chains onto. A skip, a seek or a new queue while the next track is
        // still downloading starts a newer one; chaining onto that would add a stray copy of a
        // track whose end then advances the queue early (a skipped-to song cut off after a few
        // seconds). The track id alone can't tell them apart: after a skip, the song now playing
        // is often the very one being fetched.
        let chainedOnto = schedulingGeneration
        prefetchNextTask = Task { [weak self] in
            guard let self, await shouldPrefetch(next) else { return }
            guard let url = try? await fileCache.localURL(trackId: next.id) else { return }
            guard let file = try? AVAudioFile(forReading: url) else { return }
            guard !Task.isCancelled, schedulingGeneration == chainedOnto,
                  let lastBoundary = boundaries.last, lastBoundary.trackId == currentTrack?.id else { return }

            let generation = schedulingGeneration
            activeNode.scheduleFile(file, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.schedulingGeneration == generation else { return }
                    self.handleActiveNodeConsumedSegment()
                }
            }
            boundaries.append(ScheduledBoundary(
                trackId: next.id, startFrame: lastBoundary.endFrame,
                endFrame: lastBoundary.endFrame + file.length, sampleRate: file.processingFormat.sampleRate,
                trackPositionOffsetSecs: 0
            ))
        }
    }

    /// Fires once a scheduled segment has *actually finished playing* — for the second-to-last
    /// boundary that means "the next chained file is now the one actually audible," which is
    /// exactly when book-keeping (queue position, progress, Now Playing, prefetching the
    /// *following* track) needs to catch up; for the true last boundary it means the whole
    /// gapless chain — or a lone track with no prefetch ready in time — has finished.
    ///
    /// Every scheduling call in this file uses `completionCallbackType: .dataPlayedBack`, not
    /// `.dataConsumed` — `.dataConsumed` fires once a file's data is fully *read into the
    /// buffer*, which for a compressed file on a fast machine can happen well before that data
    /// has actually finished being *heard*.
    ///
    /// That alone wasn't the whole bug, though — the real one (found via live verification,
    /// reproduced 3/3 times): `AVAudioPlayerNode.stop()` immediately fires the completion
    /// handler of every pending file it cancels, *regardless* of `completionCallbackType`. Since
    /// gapless mode always has the next track pre-chained onto the same node
    /// (`schedulePrefetchAndChainNext`), every manual skip/seek — which starts with
    /// `activeNode.stop()` in `loadAndPlay` — fired two "completions" at once: one for the track
    /// being abandoned, one for the already-chained prefetch. Each called this method, each
    /// advanced the queue and reactively loaded another track, which chained another prefetch,
    /// which the *next* `stop()` cancelled the same way — a self-sustaining cascade with no
    /// relationship to real playback timing (confirmed live: over 200 tracks advanced in ~3
    /// seconds from two single clicks). `schedulingGeneration` fixes this: every completion
    /// closure captures the generation active when it was scheduled and this method's callers
    /// check it's still current before treating the callback as real — a stale generation means
    /// it fired only because a *newer* load's `stop()` cancelled it.
    private func handleActiveNodeConsumedSegment() {
        // An engine that stopped on its own (a call, a change of output) reports everything
        // still scheduled as played. That is lost audio, not the end of the song.
        guard engine.isRunning else {
            Logger.playback.info("scheduled audio dropped by a stopped engine at \(self.currentTime, format: .fixed(precision: 1), privacy: .public)")
            if currentTrack != nil { scheduleLost = true }
            return
        }
        guard var queue, let finishedTrack = currentTrack else { return }
        // The sleep timer's "end of this track": the next track becomes current as usual — in
        // gapless mode it is already chained and has just begun — and playback pauses at its
        // start, so Play goes on from there.
        let stopsHere = sleepTimer.consumeEndOfItem()
        let finishedDuration = Double(finishedTrack.durationSecs ?? Int(currentTime))
        closeSpan(atPositionSecs: finishedDuration, reason: .completed)

        guard let next = queue.advance(repeatMode: repeatMode) else {
            isPlaying = false
            currentTrack = nil
            stopTicking()
            nowPlayingController.clear()
            scheduleEngineIdle()
            self.queue = queue
            // Played to the end: the next Play on this container should start it over, not
            // resume onto the last second of the final track.
            if let containerId = currentContainerId { resumeStore?.clearResume(containerId: containerId) }
            return
        }
        self.queue = queue
        saveResumePoint(track: next, positionSecs: 0)

        // Already chained (the common, truly-gapless case): the boundary list already has an
        // entry starting where the finished track ended, so just adopt it as current and keep
        // ticking — no reload, no new `scheduleFile` call, nothing for the audio thread to do.
        if boundaries.count > 1, boundaries[1].trackId == next.id {
            boundaries.removeFirst()
            currentTrack = next
            // Same node as the track before, so the gain changes at the boundary.
            applyGain(for: next, on: activeNode)
            duration = Double(next.durationSecs ?? 0)
            // The boundary was built from the prefetched file, so it knows the length even when
            // the server does not. Without this the scrub bar went back to "-0:00" at the first
            // track change — the gap `adoptDurationFromFile` could not reach, because a chained
            // or crossfaded track never goes through `loadAndPlay` at all.
            adoptDurationFromBoundary(boundaries[0])
            loadArtwork(track: next)
            pushNowPlayingInfo()
            // The other paths start a track through `beginPlaybackAfterLoad` or the crossfade,
            // which report it; a chained track never passes through either.
            openSpan(atPositionSecs: 0)
            if !settingsStore.crossfadeEnabled {
                schedulePrefetchAndChainNext()
            }
            if stopsHere {
                pauseAudioOnly()
                // The ticks stop with the pause, before the first one for this track: where the
                // node stopped, a moment into it.
                if let frames = elapsedFrames(of: activeNode), let boundary = boundaries.first {
                    currentTime = boundary.trackPositionOffsetSecs + max(0, Double(frames - boundary.startFrame) / boundary.sampleRate)
                } else {
                    currentTime = 0
                }
            }
            return
        }

        // The prefetch didn't win the race — reactively load, same as `PlaybackEngine`'s own
        // file-end handling. A real (rare) gap, not a silent claim of gaplessness.
        Task {
            await loadAndPlay(track: next)
            if stopsHere { pause() }
        }
    }

    // MARK: - Crossfade

    /// For tests: how much of the outgoing track was left when the last crossfade began.
    private(set) var crossfadeBeganWithSecsLeft: Double?

    /// Called from the tick loop once within `fadeDurationSecs` of the current track ending, in
    /// crossfade mode only. Starts the next track on the idle node at volume 0 and ramps both
    /// nodes' volumes over the configured duration — real overlap, unlike gapless chaining on
    /// one node, which is exactly why crossfade needs the second node at all.
    private func beginCrossfade() {
        // Sleeping at the end of this track: it plays to its end, unfaded.
        guard !sleepTimer.stopsAtEndOfItem else { return }
        guard !isCrossfading, !isPreparingCrossfade, let queue, let next = queue.trackAfterCurrent(repeatMode: repeatMode),
              let outgoingTrack = currentTrack
        else { return }
        if let frames = elapsedFrames(of: activeNode), let boundary = boundaries.first {
            crossfadeBeganWithSecsLeft = Double(boundary.endFrame - frames) / boundary.sampleRate
        }
        let fadeSecs = settingsStore.fadeDurationSecs
        // Only "preparing" while the next file is fetched: the ticks go on showing the outgoing
        // track. Setting `isCrossfading` here froze the position (and the title) for as long as
        // the fetch took, a whole download when the next song wasn't on the phone yet.
        isPreparingCrossfade = true

        crossfadeTask = Task { [weak self] in
            guard let self else { return }
            let url = try? await fileCache.localURL(trackId: next.id)
            isPreparingCrossfade = false
            guard let url, let file = try? AVAudioFile(forReading: url), !Task.isCancelled else { return }
            // The outgoing track ended (or was left) while the file arrived: the ordinary end of
            // track already moved on, and a fade now would start a third song over it.
            guard isPlaying, currentTrack?.id == outgoingTrack.id,
                  self.queue?.trackAfterCurrent(repeatMode: repeatMode)?.id == next.id
            else { return }

            let outgoingNode = activeNode
            let incomingNode = idleNode
            incomingNode.stop()
            incomingNode.volume = 0
            // Bumped before scheduling: `outgoingNode.stop()` once the fade completes fires the
            // completion handler still registered for the outgoing track, which must not match
            // the current generation — it would advance the queue a second time, skipping a song
            // right after every crossfade.
            schedulingGeneration += 1
            let generation = schedulingGeneration
            incomingNode.scheduleFile(file, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.schedulingGeneration == generation else { return }
                    self.handleActiveNodeConsumedSegment()
                }
            }
            isCrossfading = true
            applyGain(for: next, on: incomingNode)
            incomingNode.play()

            // The incoming track is what plays from here: the title, cover and position switch
            // now, as the fade starts, and the position counts from its start. They used to wait
            // for the fade's end, with the position frozen meanwhile.
            closeSpan(atPositionSecs: currentTime, reason: .completed)
            activeIsA.toggle()
            boundaries = [ScheduledBoundary(
                trackId: next.id, startFrame: 0, endFrame: file.length,
                sampleRate: file.processingFormat.sampleRate, trackPositionOffsetSecs: 0
            )]
            var queue = self.queue
            queue?.advance()
            self.queue = queue
            currentTrack = next
            currentTime = 0
            duration = Double(next.durationSecs ?? 0)
            adoptDurationFromFile(file)
            loadArtwork(track: next)
            pushNowPlayingInfo()
            openSpan(atPositionSecs: 0)

            let steps = 20
            let stepNanos = UInt64((fadeSecs / Double(steps)) * 1_000_000_000)
            let targetVolume = self.isMuted ? 0 : self.volume
            for step in 1...steps {
                guard !Task.isCancelled else { return }
                let fraction = Float(step) / Float(steps)
                outgoingNode.volume = targetVolume * (1 - fraction)
                incomingNode.volume = targetVolume * fraction
                try? await Task.sleep(nanoseconds: stepNanos)
            }
            guard !Task.isCancelled else { return }
            outgoingNode.stop()
            outgoingNode.volume = targetVolume
            isCrossfading = false
        }
    }

    // MARK: - Ticking / progress

    /// Set by the app when no screen of it is visible: the position then moves once a second
    /// instead of four times, since only the lock screen (which counts on its own) could show it.
    public var isInBackground = false {
        didSet {
            guard isInBackground != oldValue, tickTask != nil else { return }
            startTicking()
        }
    }

    var tickIntervalSecs: Double { isInBackground ? 1 : 0.25 }
    /// A crossfade due between two ticks starts on time from this, not up to a tick late.
    private var crossfadeStartTask: Task<Void, Never>?

    private func startTicking() {
        stopTicking()
        let nanos = UInt64(tickIntervalSecs * 1_000_000_000)
        tickTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: nanos)
                guard !Task.isCancelled else { return }
                await self.tick()
            }
        }
    }

    private func stopTicking() {
        tickTask?.cancel()
        tickTask = nil
        crossfadeStartTask?.cancel()
        crossfadeStartTask = nil
    }

    private func tick() async {
        // During a crossfade the active node is already the incoming one, with its own
        // boundary: the position is that track's, as the screen shows it.
        guard isPlaying else { return }
        guard let (nodeElapsedFrames, boundary) = nodePosition() else { return }

        currentTime = boundary.trackPositionOffsetSecs
            + Double(nodeElapsedFrames - boundary.startFrame) / boundary.sampleRate
        currentTimeReadAt = Date()
        if !currentChapters.isEmpty, currentChapterIndex != shownChapterIndex {
            pushNowPlayingInfo()
        }

        // Grounded in the real file's own remaining frames (`boundary.endFrame`, set from
        // `AVAudioFile.length` when the track was scheduled), not `duration - currentTime`
        // (server-reported `durationSecs`) — confirmed live via temporary structured logging
        // that the two can disagree by a few hundred milliseconds even for an ordinary track
        // (MP3 VBR headers/encoder delay are the usual cause). That gap meant the crossfade
        // could start with *less* real audio left than `fadeDurationSecs` itself needs, so the
        // outgoing track went silent before the fade-out finished ramping — audible as "no real
        // fade," exactly the live report this fixes.
        let remainingRealSecs = Double(boundary.endFrame - nodeElapsedFrames) / boundary.sampleRate
        // Not while the track is still arriving: its boundary then ends with the data so far,
        // and a playback that caught up with the network would be taken for the track's end —
        // a song skipped to faded out after its first ten seconds or so.
        if settingsStore.crossfadeEnabled, !isCrossfading, !isPreparingCrossfade, hasNextTrack, !streamStillArriving {
            let lead = remainingRealSecs - settingsStore.fadeDurationSecs
            if lead <= 0 {
                beginCrossfade()
            } else if lead < tickIntervalSecs, crossfadeStartTask == nil {
                // Due before the next tick, which at one a second would leave the fade short
                // of audio: started from here, at its time.
                let trackId = currentTrack?.id
                crossfadeStartTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(lead * 1_000_000_000))
                    guard let self, !Task.isCancelled else { return }
                    self.crossfadeStartTask = nil
                    guard self.isPlaying, !self.isCrossfading, !self.isPreparingCrossfade, self.currentTrack?.id == trackId else { return }
                    self.beginCrossfade()
                }
            }
        }
    }

    /// A local file's on-disk (encoded) format, read the same way `AVAudioFile.fileFormat`
    /// exposes it — distinct from `.processingFormat`, which is the decoded PCM shape the engine
    /// actually schedules and tells nothing about the source codec/bit depth the format badge
    /// needs. Bitrate isn't derivable from `AVAudioFile` without reading the container's own
    /// metadata, so it's left `nil` here — the badge only needs it as a nice-to-have, not the
    /// codec name/sample rate/bit depth that make it legible at all.
    private static func formatInfo(from format: AVAudioFormat) -> AudioStreamDecoder.FormatInfo {
        let asbd = format.streamDescription.pointee
        return AudioStreamDecoder.FormatInfo(
            sampleRate: asbd.mSampleRate, channelCount: asbd.mChannelsPerFrame,
            bitsPerChannel: asbd.mBitsPerChannel > 0 ? asbd.mBitsPerChannel : nil,
            formatID: asbd.mFormatID, bitrate: nil
        )
    }

    /// Every write to `currentFormatSnapshot` for a newly-known format (as opposed to the
    /// `nil` reset at the top of `loadAndPlay`) goes through here, so hi-res session negotiation
    /// happens exactly once per track, right as its real format becomes known, rather than at
    /// every one of the three call sites separately.
    private func updateFormatSnapshot(_ info: AudioStreamDecoder.FormatInfo) {
        currentFormatSnapshot = info
        nowPlayingController.preferSampleRate(info.sampleRate)
    }

    /// Where the active node is, and the scheduled segment that position falls in.
    private func nodePosition() -> (frames: AVAudioFramePosition, boundary: ScheduledBoundary)? {
        guard let frames = elapsedFrames(of: activeNode),
              let boundary = boundaries.first(where: { frames >= $0.startFrame && frames < $0.endFrame }) ?? boundaries.first
        else { return nil }
        return (frames, boundary)
    }

    /// When `currentTime` was last read from the node.
    private var currentTimeReadAt: Date?

    /// The position this moment, not at the last tick (a quarter of a second ago, a whole second
    /// in the background). A song loaded again from the tick's position replayed that much: the
    /// "same short bit played twice" when play came back after a pause or a change of output.
    /// Read from the node when it can say; a node reset by a change of output no longer can, and
    /// then the time since the last reading is added while it was playing.
    func positionNow() -> Double {
        if let (frames, boundary) = nodePosition() {
            return boundary.trackPositionOffsetSecs + Double(frames - boundary.startFrame) / boundary.sampleRate
        }
        guard isPlaying, let readAt = currentTimeReadAt else { return currentTime }
        let since = min(max(Date().timeIntervalSince(readAt), 0), 2)
        return duration > 0 ? min(currentTime + since, duration) : currentTime + since
    }

    private func elapsedFrames(of node: AVAudioPlayerNode) -> AVAudioFramePosition? {
        guard let nodeTime = node.lastRenderTime, let playerTime = node.playerTime(forNodeTime: nodeTime) else {
            return nil
        }
        return playerTime.sampleTime
    }

    /// For the app's background/terminate hook: audio may keep playing in the background, so
    /// this is not the same as pausing.
    public func saveProgressForTeardown() {
        saveProgressNow()
    }

    private func saveProgressNow() {
        guard let track = currentTrack else { return }
        saveResumePoint(track: track, positionSecs: currentTime)
    }

    /// Records this container's resume point (on pause, stop and track change) as a
    /// whole-container fact: which track, and where in it.
    private func saveResumePoint(track: Track, positionSecs: Double) {
        guard let containerId = currentContainerId else { return }
        resumeStore?.saveResume(containerId: containerId, trackId: track.id, positionSecs: positionSecs)
    }

    // MARK: - Playback events

    private func openSpan(atPositionSecs positionSecs: Double) {
        guard let track = currentTrack else { return }
        onPlaybackStarted?(track, positionSecs)
    }

    private func closeSpan(atPositionSecs positionSecs: Double, reason: PlaybackStopReason = .seeked) {
        guard let track = currentTrack else { return }
        onPlaybackStopped?(track, positionSecs, reason)
    }

    // MARK: - Now Playing

    private func wireRemoteCommands() {
        nowPlayingController.onPlay = { [weak self] in self?.resumeAudioOnly() }
        nowPlayingController.onPause = { [weak self] in self?.pauseAudioOnly() }
        nowPlayingController.onSeek = { [weak self] time in Task { await self?.seek(to: time) } }
        nowPlayingController.onNextTrack = { [weak self] in self?.next() }
        nowPlayingController.onPreviousTrack = { [weak self] in self?.previous() }
    }

    private func pushNowPlayingInfo() {
        // In a concert the lock screen names the song playing, with the concert as its album.
        let chapter = currentChapter
        shownChapterIndex = currentChapterIndex
        nowPlayingController.update(
            title: chapter?.title ?? currentTrack?.title ?? "",
            artist: currentTrack?.artist,
            album: chapter != nil ? currentTrack?.title : currentTrack?.album,
            duration: duration,
            elapsedTime: currentTime,
            rate: isPlaying ? 1 : 0,
            artwork: currentArtwork,
            hasNextTrack: canSkipForward,
            // The lock screen is refreshed now and then, not every tick, so it cannot follow the
            // restart threshold: there "previous" stays available for any track long enough to restart.
            hasPreviousTrack: hasPreviousTrack || duration > Self.restartThreshold
        )
    }

    private func loadArtwork(track: Track) {
        artworkTask?.cancel()
        currentArtwork = nil
        guard let artworkProvider else { return }
        artworkTask = Task { [weak self] in
            guard let data = await artworkProvider(track),
                  let image = NowPlayingImage(data: data),
                  !Task.isCancelled
            else { return }
            self?.currentArtwork = image
            self?.pushNowPlayingInfo()
        }
    }
}

/// Why audio for a track stopped.
public enum PlaybackStopReason: Sendable {
    /// Played to its end.
    case completed
    /// The listener moved to another track in the queue.
    case skipped
    /// Paused: the same listening may go on.
    case paused
    /// Stopped: the player was closed or emptied.
    case stopped
    /// Something else was started in its place.
    case replaced
    /// The position jumped within the same track.
    case seeked
}

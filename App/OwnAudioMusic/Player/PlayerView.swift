import MusicEngine
import SwiftUI

/// The full player: blurred-cover background, large cover, title, a format badge, scrubber,
/// transport, and a row of tools (shuffle, repeat, crossfade, sleep timer, queue, AirPlay).
struct PlayerView: View {
    private enum ActiveSheet: Identifiable {
        case queue, sleepTimer, crossfade, lyrics, equalizer, chapters, identify
        var id: Self { self }
    }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var activeSheet: ActiveSheet?
    @State private var isUndoingIdentify = false

    private var engine: PlaybackEngine { model.engine }

    /// The song playing, where it can be identified: on the active own.audio server with the
    /// module, and the listener's own -- the server identifies no one else's songs.
    private var identifiable: (server: IdentifyAccess.Server, songId: String)? {
        guard let track = engine.currentTrack, let (serverId, songId) = TrackID.parse(track.id),
              serverId == model.activeServerId, let server = IdentifyAccess.shared.server(model),
              server.searches, model.mayIdentify(songId: songId)
        else { return nil }
        return (server, songId)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                ambientBackground
                content
            }
            .toolbarBackground(.hidden, for: .navigationBar)
            .playerKeyboardShortcuts { dismiss() }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                    .accessibilityLabel("Close Player")
                    .accessibilityIdentifier("player.close")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Haptics.impact(.light)
                        // The player closes itself once nothing is playing.
                        engine.stop()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                    .accessibilityLabel("Stop Playback")
                    .accessibilityIdentifier("player.stop")
                }
            }
        }
        // A screen of controls: past this size the transport and tools no longer fit. Lists
        // elsewhere in the app scale all the way.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .queue: QueueSheet()
            case .sleepTimer: SleepTimerSheet(timer: engine.sleepTimer)
            case .crossfade: CrossfadeSheet(settings: model.playbackSettings)
            case .lyrics: LyricsView()
            case .equalizer: EqualizerView(store: model.equalizer)
            case .chapters: ChaptersSheet()
            case .identify:
                if let identifiable, let track = engine.currentTrack {
                    let client = identifiable.server.client
                    let songId = identifiable.songId
                    RecordingPicker(
                        songTitle: track.title, songArtist: track.artist, songAlbum: track.album,
                        durationSecs: track.durationSecs,
                        search: { try await client.searchRecordings(track: songId, $0) },
                        choose: { recording, release in
                            try await client.identify(track: songId, recording: recording, release: release)
                        }
                    )
                }
            }
        }
        .confirmationDialog("Put this song back as its file says, with no MusicBrainz match?", isPresented: $isUndoingIdentify, titleVisibility: .visible) {
            Button("Undo Identify", role: .destructive) {
                guard let identifiable else { return }
                let client = identifiable.server.client
                let songId = identifiable.songId
                model.perform { try await undoIdentify(client, songId) }
            }
        }
        .onChange(of: engine.currentTrack == nil) { _, isEmpty in
            if isEmpty { dismiss() }
        }
        .task(id: engine.currentTrack?.id) {
            if let id = engine.currentTrack?.id { await model.refreshState(trackId: id) }
        }
    }

    /// Kept dark even with no cover, so the white controls stay legible.
    private var ambientBackground: some View {
        ZStack {
            Color.black
            if let track = engine.currentTrack {
                CoverArtView(artworkId: track.artworkId, pointSize: 300)
                    .scaledToFill()
                    .blur(radius: 60)
                    .overlay(Color.black.opacity(0.55))
                    .id(track.id)
                    .transition(.opacity.animation(.easeInOut(duration: Theme.coverCrossfade)))
            }
        }
        .ignoresSafeArea()
    }

    private var content: some View {
        // `maxWidth: .infinity` stops the horizontal tool row's content width leaking into
        // the layout of its siblings.
        VStack(spacing: Theme.Spacing.xl) {
            Spacer(minLength: 0)
            cover
            titles
            PlayerScrubber(engine: engine)
            transport
            if let errorMessage = engine.errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("player.error")
            }
            Spacer(minLength: 0)
            tools
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
    }

    private var cover: some View {
        Group {
            if let track = engine.currentTrack {
                CoverArtView(artworkId: track.artworkId, pointSize: PlayerLayout.coverSide)
                    .id(track.id)
                    .transition(.opacity.animation(.easeInOut(duration: Theme.coverCrossfade)))
            } else {
                Rectangle().fill(Color.white.opacity(0.1))
            }
        }
        // A square up to the usual size, smaller when the height runs out: in a short Mac
        // window a fixed cover pushed the transport and the tools out of sight.
        .aspectRatio(1, contentMode: .fit)
        .frame(maxWidth: PlayerLayout.coverSide, maxHeight: PlayerLayout.coverSide)
        .layoutPriority(-1)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.cover))
        .shadow(radius: 16)
        // Swipe the cover left for the next track, right for the previous one. The minimum
        // distance and the horizontal check keep a diagonal touch from skipping.
        .gesture(
            DragGesture(minimumDistance: 24).onEnded { value in
                guard engine.currentTrack != nil, abs(value.translation.width) > abs(value.translation.height) else { return }
                if value.translation.width < 0 {
                    guard engine.canSkipForward else { return }
                    Haptics.impact(.light)
                    engine.next()
                } else {
                    guard engine.canGoBack else { return }
                    Haptics.impact(.light)
                    engine.previous()
                }
            }
        )
        .accessibilityIdentifier("player.cover")
        // The sleep timer on the cover, as in the books and podcasts apps. Outside the cover's
        // identifier, which would otherwise take over the badge's.
        .overlay(alignment: .topTrailing) {
            if engine.sleepTimer.isActive {
                Group {
                    if let remaining = engine.sleepTimer.remainingSecs {
                        Label(formatDuration(remaining), systemImage: "moon.zzz.fill")
                    } else {
                        Label("End of track", systemImage: "moon.zzz.fill")
                    }
                }
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, Theme.Spacing.sm)
                .padding(.vertical, Theme.Spacing.xs)
                .background(.black.opacity(0.55), in: Capsule())
                .padding(Theme.Spacing.sm)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("player.sleepBadge")
            }
        }
    }

    private var titles: some View {
        VStack(spacing: 4) {
            // The marquee's `GeometryReader` takes all the width offered, so in a plain HStack it
            // pushed the star off screen. It gets an explicit width that leaves room for the star
            // on each side, keeping the title centred.
            ZStack(alignment: .trailing) {
                // In a concert, the song playing; the concert is below, as the album.
                MarqueeText(text: engine.currentChapter?.title ?? engine.currentTrack?.title ?? "", font: .title2.bold())
                    .foregroundStyle(.white)
                    .frame(width: PlayerLayout.contentWidth - 2 * Theme.minTarget)
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("player.title")
                // Opposite the star, "not for me": own.audio plays the song less often in this
                // listener's mixes, and the player moves on.
                if let track = engine.currentTrack, model.capabilities.contains(.dislikes), !model.isOffline {
                    Button {
                        Haptics.impact(.light)
                        model.perform { try await model.dislike(track.id) }
                    } label: {
                        Image(systemName: "hand.thumbsdown")
                            .font(.system(size: 20))
                            .foregroundStyle(Color.white.opacity(0.8))
                            .frame(width: Theme.minTarget, height: Theme.minTarget)
                            .contentShape(Rectangle())
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("Not for Me")
                    .accessibilityHint("Plays this song less often in your mixes and skips to the next one")
                    .accessibilityIdentifier("player.dislike")
                }
                if let track = engine.currentTrack {
                    let starred = model.isFavorite(track.id)
                    Button {
                        Haptics.impact(.light)
                        model.perform { try await model.toggleFavorite(track.id, kind: .song) }
                    } label: {
                        // A fixed size: it sits in a fixed-width slot beside the title.
                        Image(systemName: starred ? "star.fill" : "star")
                            .font(.system(size: 22))
                            .foregroundStyle(starred ? Color.yellow : Color.white.opacity(0.8))
                            .frame(width: Theme.minTarget, height: Theme.minTarget)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(starred ? "Unfavorite" : "Favorite")
                    .accessibilityIdentifier("player.star")
                }
            }
            .frame(width: PlayerLayout.contentWidth)
            Text([engine.currentTrack?.artist, engine.currentChapter != nil ? engine.currentTrack?.title : engine.currentTrack?.album]
                .compactMap { $0 }.joined(separator: " · "))
                .font(.headline)
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(1)
                .frame(maxWidth: PlayerLayout.contentWidth)
            if let badge = FormatBadge.text(for: engine.currentFormat, gainDb: engine.appliedGainDb) {
                Text(badge)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.6))
                    .padding(.top, 2)
                    .accessibilityLabel("Format: \(badge)")
            }
            if let chapter = engine.currentChapterIndex {
                Button {
                    activeSheet = .chapters
                } label: {
                    Label("Song \(chapter + 1) of \(engine.currentChapters.count)", systemImage: "list.bullet")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, Theme.Spacing.md)
                        .padding(.vertical, Theme.Spacing.xs)
                        .background(.white.opacity(0.15), in: Capsule())
                }
                .padding(.top, 2)
                .accessibilityIdentifier("player.chapters")
            } else if let trackIndex = engine.trackIndexDisplay {
                Text("Track \(trackIndex.current) of \(trackIndex.total)")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.5))
            }
        }
        .padding(.horizontal, Theme.Spacing.screenEdge)
    }


    private var transport: some View {
        HStack(spacing: Theme.Spacing.xxl) {
            Button {
                Haptics.impact(.light)
                engine.previous()
            } label: {
                Image(systemName: "backward.fill")
                    .font(.title)
                    .frame(minWidth: Theme.minTarget, minHeight: Theme.minTarget)
                    .contentShape(Rectangle())
            }
            .disabled(!engine.canGoBack)
            .opacity(engine.canGoBack ? 1 : 0.35)
            .accessibilityIdentifier("player.previous")
            .accessibilityLabel("Previous")

            Button {
                Haptics.impact(.medium)
                engine.togglePlayPause()
            } label: {
                Group {
                    if engine.isLoading || engine.isBuffering {
                        ProgressView().tint(.white).controlSize(.large)
                    } else {
                        Image(systemName: engine.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 64))
                    }
                }
                .frame(width: 72, height: 72)
            }
            .accessibilityIdentifier("player.playPause")
            .accessibilityLabel(engine.isPlaying ? "Pause" : "Play")

            Button {
                Haptics.impact(.light)
                engine.next()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.title)
                    .frame(minWidth: Theme.minTarget, minHeight: Theme.minTarget)
                    .contentShape(Rectangle())
            }
            .disabled(!engine.canSkipForward)
            .opacity(engine.canSkipForward ? 1 : 0.35)
            .accessibilityIdentifier("player.next")
            .accessibilityLabel("Next")
        }
        .foregroundStyle(.white)
    }

    /// Scrolls sideways if it doesn't fit; the same width clamp as the scrubber keeps the row
    /// from starting mid-content.
    private var tools: some View {
        GeometryReader { geometry in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Spacing.md) {
                    tool("quote.bubble", "Lyrics", isEnabled: engine.currentTrack != nil) {
                        activeSheet = .lyrics
                    }
                    tool(
                        engine.isShuffled ? "shuffle.circle.fill" : "shuffle", "Shuffle",
                        isActive: engine.isShuffled
                    ) {
                        Haptics.selection()
                        engine.setShuffled(!engine.isShuffled)
                    }
                    tool(repeatImage, "Repeat", isActive: engine.repeatMode != .off) {
                        Haptics.selection()
                        engine.setRepeatMode(nextRepeatMode)
                    }
                    .accessibilityValue(repeatValue)
                    tool("waveform.path.ecg", "Crossfade", isActive: model.playbackSettings.crossfadeEnabled) {
                        activeSheet = .crossfade
                    }
                    tool("slider.horizontal.3", "EQ", isActive: model.equalizer.enabled) {
                        activeSheet = .equalizer
                    }
                    tool(
                        engine.sleepTimer.isActive ? "moon.zzz.fill" : "moon.zzz", "Sleep",
                        isActive: engine.sleepTimer.isActive
                    ) {
                        activeSheet = .sleepTimer
                    }
                    tool("list.bullet", "Queue", isEnabled: engine.currentTrack != nil) {
                        activeSheet = .queue
                    }
                    if identifiable != nil {
                        // The same two actions as a song's More menu, for the song playing.
                        Menu {
                            Button {
                                activeSheet = .identify
                            } label: {
                                Label("Identify…", systemImage: "magnifyingglass")
                            }
                            Button(role: .destructive) {
                                isUndoingIdentify = true
                            } label: {
                                Label("Undo Identify…", systemImage: "arrow.uturn.backward")
                            }
                        } label: {
                            toolLabel("waveform.badge.magnifyingglass", "Identify")
                        }
                        .foregroundStyle(.white)
                        .accessibilityIdentifier("player.identify")
                    }
                    AirPlayRouteButton()
                        .frame(width: Theme.minTarget, height: Theme.minTarget)
                        .accessibilityLabel("AirPlay")
                }
                .padding(.horizontal, Theme.Spacing.screenEdge)
                .frame(minWidth: min(geometry.size.width, PlayerLayout.columnWidth))
            }
            .frame(width: min(geometry.size.width, PlayerLayout.columnWidth), height: geometry.size.height)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .frame(height: Theme.minTarget + 20)
    }

    private func tool(
        _ systemImage: String, _ label: LocalizedStringKey, isActive: Bool = false, isEnabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            Haptics.impact(.soft)
            action()
        } label: {
            toolLabel(systemImage, label)
        }
        .disabled(!isEnabled)
        .foregroundStyle(!isEnabled ? AnyShapeStyle(Color.white.opacity(0.3)) : isActive ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.white))
    }

    private func toolLabel(_ systemImage: String, _ label: LocalizedStringKey) -> some View {
        VStack(spacing: 2) {
            Image(systemName: systemImage).font(.title3)
            Text(label).font(.caption2)
        }
        .frame(minWidth: Theme.minTarget, minHeight: Theme.minTarget)
        .contentShape(Rectangle())
    }

    /// Off → All → One → Off, one button, like Apple Music.
    private var nextRepeatMode: RepeatMode {
        switch engine.repeatMode {
        case .off: .all
        case .all: .one
        case .one: .off
        }
    }

    private var repeatImage: String {
        switch engine.repeatMode {
        case .off: "repeat"
        case .all: "repeat.circle.fill"
        case .one: "repeat.1.circle.fill"
        }
    }

    /// An icon alone gives VoiceOver nothing to tell the three states apart.
    private var repeatValue: Text {
        switch engine.repeatMode {
        case .off: Text("Off")
        case .all: Text("All")
        case .one: Text("One")
        }
    }
}

/// The position and the times under it, on their own: the engine's clock moves four times a
/// second, and only this redraws with it, not the whole player (the blurred cover behind it is
/// costly to draw).
private struct PlayerScrubber: View {
    let engine: PlaybackEngine
    /// Where the listener has dragged to, held until the seek has landed, so the bar doesn't
    /// jump back to the old position meanwhile.
    @State private var seekTarget: Double?
    @State private var isScrubbing = false

    /// `Slider`-style controls go blank on a non-finite value, without crashing; a stream's first
    /// moments can produce one.
    private var currentTimeSafe: Double {
        let value = engine.currentTime
        guard value.isFinite else { return 0 }
        return min(max(value, 0), durationSafe)
    }

    /// Never zero: a 0...0 range is its own invisible control.
    private var durationSafe: Double {
        let value = engine.duration
        guard value.isFinite, value > 0 else { return 1 }
        return value
    }

    private var shownTime: Double { seekTarget ?? currentTimeSafe }

    var body: some View {
        VStack(spacing: Theme.Spacing.xs) {
            PlaybackScrubber(
                progress: shownTime / durationSafe,
                buffered: engine.bufferedTime / durationSafe,
                onScrub: { fraction in
                    if !isScrubbing { Haptics.selection() }
                    isScrubbing = true
                    seekTarget = fraction * durationSafe
                },
                onScrubEnded: { fraction in
                    let target = fraction * durationSafe
                    seekTarget = target
                    isScrubbing = false
                    Task {
                        await engine.seek(to: target)
                        // A newer drag has its own target; leave that one alone.
                        if !isScrubbing, seekTarget == target { seekTarget = nil }
                    }
                }
            )
            // A fixed height: a `GeometryReader` takes all the height it is offered.
            .frame(maxWidth: .infinity)
            .frame(height: Theme.minTarget)
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("player.scrubber")
            .accessibilityLabel("Playback position")
            .accessibilityValue("\(formatDuration(currentTimeSafe)) of \(formatDuration(durationSafe))")
            .accessibilityAdjustableAction { direction in
                let step = durationSafe * 0.05
                let target = min(max(currentTimeSafe + (direction == .increment ? step : -step), 0), durationSafe)
                Task { await engine.seek(to: target) }
            }

            HStack {
                Text(formatDuration(shownTime))
                Spacer()
                Text("-" + formatDuration(max(durationSafe - shownTime, 0)))
            }
            .frame(maxWidth: PlayerLayout.contentWidth)
            .font(.caption.monospacedDigit())
            .foregroundStyle(.white.opacity(0.6))
            .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Theme.Spacing.screenEdge)
    }
}

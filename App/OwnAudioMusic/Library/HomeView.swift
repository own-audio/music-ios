import MusicLibrary
import SwiftUI

/// The tab the app opens on: Shuffle All, then what was played lately, what's new, and the
/// playlists. Settings is a gear here rather than a tab of its own.
struct HomeView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @State private var recent: [Album] = []
    @State private var newest: [Album] = []
    @State private var playlists: [Playlist] = []
    @State private var state: LoadState<Void> = .loading
    @State private var isShuffling = false
    @State private var isShowingSettings = false
    @State private var isShowingUploads = false

    /// An empty own.audio library has nothing to shuffle; the card that says how to fill it
    /// takes the top instead.
    private var isEmptyLibrary: Bool {
        if case .loaded = state { return recent.isEmpty && newest.isEmpty && playlists.isEmpty && !model.isOffline }
        return false
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.xl) {
                if let server = model.activeServer, model.uploads.jobs(on: server.id).contains(where: { $0.stage != .done }) {
                    uploadStatus(server)
                        .padding(.horizontal, Theme.Spacing.screenEdge)
                }
                if !isEmptyLibrary {
                    HStack(spacing: Theme.Spacing.sm) {
                        Button {
                            shuffleAll()
                        } label: {
                            Group {
                                if isShuffling {
                                    ProgressView()
                                } else {
                                    Label("Shuffle All", systemImage: "shuffle")
                                }
                            }
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, Theme.Spacing.sm)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isShuffling)
                        .accessibilityIdentifier("home.shuffleAll")
                        // Uploading stays in sight once the library has songs, not only on the
                        // empty card.
                        if let server = model.activeServer, model.canUpload(serverId: server.id) {
                            Button { isShowingUploads = true } label: {
                                Label("Upload", systemImage: "square.and.arrow.up")
                                    .font(.headline)
                                    .padding(.vertical, Theme.Spacing.sm)
                            }
                            .buttonStyle(.bordered)
                            .disabled(model.isOffline)
                            .accessibilityIdentifier("home.upload")
                        }
                    }
                    .padding(.horizontal, Theme.Spacing.screenEdge)
                }

                LoadStateView(state: state, retry: load) { _ in
                    VStack(alignment: .leading, spacing: Theme.Spacing.xl) {
                        if !recent.isEmpty {
                            albumShelf("Recently Played", albums: recent, route: .albums(.recentlyPlayed))
                        }
                        if !newest.isEmpty {
                            albumShelf(model.isOffline ? "Downloaded Albums" : "Recently Added", albums: newest, route: .albums(.newest))
                        }
                        if !playlists.isEmpty {
                            playlistShelf
                        }
                        if recent.isEmpty, newest.isEmpty, playlists.isEmpty {
                            if model.isOffline {
                                ContentUnavailableView(
                                    "Nothing Downloaded", systemImage: "arrow.down.circle",
                                    description: Text("Download albums and playlists to listen without a network.")
                                )
                            } else if let server = model.activeServer, server.kind == .ownAudio {
                                AddMusicGuide(server: server)
                                    .padding(.horizontal, Theme.Spacing.screenEdge)
                            } else {
                                ContentUnavailableView(
                                    "No Music Yet", systemImage: "music.note",
                                    description: Text("This server's library is empty.")
                                )
                            }
                        }
                    }
                }
                .frame(minHeight: 200)
            }
            .padding(.vertical, Theme.Spacing.md)
        }
        .navigationTitle("Home")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if model.servers.count > 1 {
                ToolbarItem(placement: .topBarLeading) { serverMenu }
            }
            ToolbarItem(placement: .primaryAction) {
                @Bindable var model = model
                Toggle(isOn: $model.downloadedOnly) {
                    Label("Offline Mode", systemImage: model.downloadedOnly ? "wifi.slash" : "wifi")
                }
                .toggleStyle(.button)
                .accessibilityIdentifier("home.downloadedOnly")
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    isShowingSettings = true
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
                .accessibilityIdentifier("home.settings")
            }
        }
        .sheet(isPresented: $isShowingSettings) {
            NavigationStack {
                SettingsView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { isShowingSettings = false }
                                .accessibilityIdentifier("settings.done")
                        }
                    }
            }
        }
        .refreshable { await load() }
        .task(id: model.isOffline) { await load() }
        // New songs show up as they are made while the library is empty, then once the
        // upload is through.
        .onChange(of: model.uploads.madeCount) {
            guard let server = model.activeServer else { return }
            if isEmptyLibrary || model.uploads.pendingCount(on: server.id) == 0 { Task { await load() } }
        }
        .uploadMusicSheet(isPresented: $isShowingUploads)
    }

    /// Songs still going up from this device, or some that didn't make it.
    private func uploadStatus(_ server: ServerRecord) -> some View {
        let pending = model.uploads.pendingCount(on: server.id)
        let failed = model.uploads.failedCount(on: server.id)
        return Button { isShowingUploads = true } label: {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                if pending > 0 {
                    Label("Songs left to upload: \(pending)", systemImage: "arrow.up.circle")
                    ProgressView(value: model.uploads.progress(on: server.id)).tint(Theme.Colors.accent)
                } else {
                    Label("Songs not uploaded: \(failed)", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            }
            .font(.subheadline)
            .padding(Theme.Spacing.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.miniPlayer).fill(Theme.Colors.accent.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("home.uploads")
    }

    /// With more than one server, which one the library shows is a tap away.
    private var serverMenu: some View {
        Menu {
            Picker("Server", selection: Binding(
                get: { model.activeServerId },
                set: { if let id = $0 { model.selectServer(id: id) } }
            )) {
                ForEach(model.serversInOrder) { server in
                    Label {
                        Text(server.displayName)
                    } icon: {
                        server.kind.menuIcon(dark: colorScheme == .dark)
                    }
                    .tag(Optional(server.id))
                }
            }
        } label: {
            Label(model.activeServer?.displayName ?? "", systemImage: "server.rack")
        }
        .accessibilityIdentifier("home.serverMenu")
    }

    private func albumShelf(_ title: LocalizedStringKey, albums: [Album], route: Route) -> some View {
        shelf(title, route: route) {
            ForEach(albums) { album in
                NavigationLink(value: Route.album(album)) {
                    AlbumTile(album: album, size: 140).frame(width: 140)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var playlistShelf: some View {
        shelf("Playlists", route: .playlists) {
            ForEach(playlists) { playlist in
                NavigationLink(value: Route.playlist(playlist)) {
                    VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                        CoverArtView(artworkId: model.artworkId(playlist.coverArt), pointSize: 140)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.cover))
                        Text(playlist.name).font(.subheadline.weight(.medium)).lineLimit(1)
                        Text(songCountText(playlist.songCount)).font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(width: 140)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func shelf<Content: View>(_ title: LocalizedStringKey, route: Route, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            NavigationLink(value: route) {
                HStack(spacing: Theme.Spacing.xs) {
                    Text(title).font(.title3.bold())
                    Image(systemName: "chevron.right").font(.subheadline.bold()).foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, Theme.Spacing.screenEdge)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: Theme.Spacing.lg) {
                    content()
                }
                .padding(.horizontal, Theme.Spacing.screenEdge)
            }
        }
    }

    private func load() async {
        guard let client = model.activeSource else { return }
        if model.isOffline {
            recent = []
            newest = Array(model.offlineAlbumsByDownloadDate.prefix(20))
            playlists = model.offlinePlaylists
            state = .loaded(())
            return
        }
        do {
            async let recentAlbums = client.albums(.recentlyPlayed, limit: 20)
            async let newestAlbums = client.albums(.newest, limit: 20)
            async let allPlaylists = client.playlists()
            newest = try await newestAlbums
            recent = (try? await recentAlbums) ?? []
            playlists = (try? await allPlaylists) ?? []
            state = .loaded(())
        } catch {
            state = .failed(error.userMessage)
        }
    }

    /// A random hundred from the whole library: the server picks, so it works for any size.
    private func shuffleAll() {
        guard let client = model.activeSource else { return }
        Haptics.impact(.medium)
        if model.isOffline {
            model.play(model.offlineSongs, shuffled: true, containerId: "shuffle-all")
            return
        }
        isShuffling = true
        Task {
            defer { isShuffling = false }
            do {
                let songs = try await client.randomSongs(limit: 100, genre: nil)
                model.play(songs, containerId: "shuffle-all")
            } catch {
                model.actionError = error.userMessage
            }
        }
    }
}

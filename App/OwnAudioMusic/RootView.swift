import SwiftUI

/// First run: add a server. After that four tabs, as in own.audio's music app: Home, Library,
/// Playlists and Search, with the mini player above the tab bar and the full player as a cover.
struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var isShowingPlayer = false
    @State private var tab: AppTab = .home
    @AppStorage(AccentChoice.storageKey) private var accent: AccentChoice = .app

    private enum AppTab: Hashable { case home, library, playlists, downloads, search }

    var body: some View {
        Group {
            if !model.hasLoaded {
                ProgressView()
            } else if model.servers.isEmpty {
                OnboardingView()
            } else {
                tabs
            }
        }
        .fullScreenCover(isPresented: $isShowingPlayer) {
            // On a Mac (an iPad app there) the cover is not given the window's environment, and
            // the player found no model: opening it ended the app. Passed in on purpose.
            PlayerView().environment(model)
        }
        // The widget's links.
        .onOpenURL { url in
            Task {
                if !model.hasLoaded { await model.load() }
                if await model.open(url) { isShowingPlayer = true }
            }
        }
        .alert(
            "That Didn't Work",
            isPresented: Binding(get: { model.actionError != nil }, set: { if !$0 { model.actionError = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.actionError ?? "")
        }
        // The player stopped on its own with nothing loaded, e.g. offline with nothing
        // downloaded left in the queue: the full player isn't there to show why.
        .onChange(of: model.engine.errorMessage) { _, message in
            if let message, model.engine.currentTrack == nil { model.actionError = message }
        }
        .tint(accent.color)
        // Alerts and menus are drawn by UIKit, which takes the window's tint.
        .onChange(of: accent, initial: true) { _, choice in
            for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
                for window in scene.windows { window.tintColor = UIColor(choice.color) }
            }
        }
    }

    private var tabs: some View {
        // An explicit selection: iOS 27 drew the search tab as a plain tab without one, and
        // tapping it didn't switch to it.
        TabView(selection: $tab) {
            Tab("Home", systemImage: "house", value: AppTab.home) {
                NavigationStack {
                    HomeView().libraryDestinations()
                }
                .miniPlayerInset { isShowingPlayer = true }
            }
            Tab("Library", systemImage: "square.stack", value: AppTab.library) {
                LibraryTab()
                    .miniPlayerInset { isShowingPlayer = true }
            }
            Tab("Playlists", systemImage: "music.note.list", value: AppTab.playlists) {
                NavigationStack {
                    PlaylistsView().libraryDestinations()
                }
                .miniPlayerInset { isShowingPlayer = true }
            }
            // What is on this device: where a downloaded album or playlist is found, and what
            // still plays with no network.
            Tab("Downloads", systemImage: "arrow.down.circle", value: AppTab.downloads) {
                NavigationStack {
                    DownloadsView().libraryDestinations()
                }
                .miniPlayerInset { isShowingPlayer = true }
            }
            // The search role puts it in its own capsule at the trailing edge, as in Apple's apps.
            Tab("Search", systemImage: "magnifyingglass", value: AppTab.search, role: .search) {
                NavigationStack {
                    SearchView().libraryDestinations()
                }
                .miniPlayerInset { isShowingPlayer = true }
            }
        }
        .searchOpensWithItsTab()
        .playerKeyboardShortcuts()
        // Switching servers starts every tab over: their screens belong to the old library.
        .id(model.activeServerId)
    }
}

/// A grid of sections on iPhone; on iPad, a sidebar beside the open section.
private struct LibraryTab: View {
    private enum SidebarItem: Hashable {
        case section(LibrarySection)
        case downloads
    }

    @Environment(AppModel.self) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var selection: SidebarItem? = .section(.artists)
    @State private var isUploading = false

    var body: some View {
        if sizeClass == .regular {
            NavigationSplitView {
                List(selection: $selection) {
                    ForEach(LibrarySection.available(model)) { section in
                        Label(section.title, systemImage: section.systemImage)
                            .tag(SidebarItem.section(section))
                            .accessibilityIdentifier("library.\(section.rawValue)")
                    }
                    Label("Downloads", systemImage: "arrow.down.circle")
                        .tag(SidebarItem.downloads)
                        .accessibilityIdentifier("library.downloads")
                    if let server = model.activeServer, model.canUpload(serverId: server.id) {
                        Section {
                            Button { isUploading = true } label: {
                                Label("Upload Music", systemImage: "square.and.arrow.up")
                            }
                            .accessibilityIdentifier("library.upload")
                        }
                    }
                }
                .navigationTitle("Library")
                .uploadMusicSheet(isPresented: $isUploading)
                .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 320)
            } detail: {
                NavigationStack {
                    detail.libraryDestinations()
                }
                .id(selection)
            }
        } else {
            NavigationStack {
                LibraryView().libraryDestinations()
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch selection {
        case .section(.artists): ArtistsView()
        case .section(.albums): AlbumsView(initialType: .name)
        case .section(.songs): SongsView()
        case .section(.genres): GenresView()
        case .section(.favorites): FavoritesView()
        case .section(.concerts): ConcertsView()
        case .downloads: DownloadsView()
        case nil: ContentUnavailableView("Pick a Section", systemImage: "square.stack")
        }
    }
}

/// A line above the mini player while the app is offline, so a shorter library isn't a mystery.
private struct OfflineBanner: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.isOffline {
            HStack(spacing: Theme.Spacing.sm) {
                Image(systemName: "wifi.slash")
                if model.downloadedOnly || !model.isOfflineByChoice {
                    Text(model.isOfflineByChoice ? "Offline mode · downloaded music only" : "No network · downloaded music only")
                } else if Platform.isMac {
                    // A Mac has no mobile data; a network macOS marks as expensive, such as a
                    // phone's hotspot, is what lands here.
                    Text("Metered connection · downloaded music only")
                } else {
                    Text("Mobile data · downloaded music only")
                }
                Spacer(minLength: 0)
                if model.isOfflineByChoice {
                    if model.downloadedOnly {
                        Button("Turn Off") { model.downloadedOnly = false }
                            .font(.footnote.weight(.semibold))
                    } else {
                        // "Downloaded only" on mobile data: stream smaller files instead.
                        Button("Stream") { model.mobileData = .saver }
                            .font(.footnote.weight(.semibold))
                    }
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.horizontal, Theme.Spacing.lg)
            .padding(.vertical, Theme.Spacing.sm)
            .background(.bar)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("offline.banner")
        }
    }
}

private extension View {
    func miniPlayerInset(onTap: @escaping () -> Void) -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                OfflineBanner()
                MiniPlayerBar(onTap: onTap)
            }
        }
    }
}

private extension View {
    /// iOS 27 no longer puts the search field into the Search tab by itself: the tab opened with
    /// no field at all (found in the podcasts app). Selecting the tab now opens the field, on
    /// iOS 26 as well.
    @ViewBuilder
    func searchOpensWithItsTab() -> some View {
        if #available(iOS 26, *) {
            tabViewSearchActivation(.searchTabSelection)
        } else {
            self
        }
    }
}

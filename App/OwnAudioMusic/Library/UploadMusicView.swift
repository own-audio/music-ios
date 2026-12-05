import MusicLibrary
import SwiftUI
import UniformTypeIdentifiers

/// Songs from this device to the own.audio server: single files, several at once, or whole
/// folders from the Files app, then how far they are. The upload goes on in the background.
struct UploadMusicView: View {
    @Environment(AppModel.self) private var model
    let server: ServerRecord

    private enum Picking { case songs, folders }
    @State private var picking: Picking?
    @State private var notice: String?

    private var uploads: UploadManager { model.uploads }
    private var total: Int { uploads.jobs(on: server.id).count }
    private var pending: Int { uploads.pendingCount(on: server.id) }
    private var failed: [UploadManager.Job] { uploads.jobs(on: server.id).filter { $0.stage == .failed } }
    private var done: Int { uploads.doneCount(on: server.id) }
    private var web: URL { ServerSetup.ownAudioWebAddress(for: server.host) }

    var body: some View {
        Form {
            Section {
                Button { picking = .songs } label: {
                    Label("Choose Songs…", systemImage: "music.note")
                }
                .accessibilityIdentifier("upload.songs")
                Button { picking = .folders } label: {
                    Label("Choose Folders…", systemImage: "folder")
                }
                .accessibilityIdentifier("upload.folders")
            } footer: {
                Text("Pick one song, several, or whole album folders; everything in a folder is taken, subfolders too. The server reads the titles, artists and covers from the files. The songs are yours alone until you share them.")
            }

            if let notice {
                Section { Text(notice).foregroundStyle(Theme.Colors.muted) }
            }

            if total > 0 {
                Section {
                    if pending > 0 {
                        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                            Text("Uploaded \(done + failed.count) of \(total)")
                            ProgressView(value: uploads.progress(on: server.id))
                                .tint(Theme.Colors.accent)
                        }
                        .accessibilityIdentifier("upload.progress")
                    } else if failed.isEmpty {
                        Label("Songs uploaded: \(done)", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .accessibilityIdentifier("upload.done")
                    }
                    ForEach(failed) { job in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(job.fileName).lineLimit(1)
                            Text(job.failure ?? "").font(.caption).foregroundStyle(.red)
                        }
                    }
                    if !failed.isEmpty {
                        Button("Try Again") { uploads.retryFailed(on: server.id) }
                            .accessibilityIdentifier("upload.retry")
                    }
                    if pending > 0 {
                        Button("Stop Uploading", role: .destructive) { uploads.cancelAll(on: server.id) }
                    } else {
                        Button("Clear List") {
                            uploads.cancelAll(on: server.id)
                            uploads.clearFinished(on: server.id)
                        }
                    }
                } header: {
                    Text("This Upload")
                } footer: {
                    if pending > 0 {
                        Text("It goes on when you leave the app.")
                    }
                }
            }

            Section {
                Link(destination: web.appending(path: "music/upload")) {
                    Label("Open \(web.host(percentEncoded: false) ?? web.absoluteString)", systemImage: "safari")
                }
                ShareLink(item: web.appending(path: "music/upload")) {
                    Label("Send the Link to Your Computer", systemImage: "square.and.arrow.up")
                }
            } header: {
                Text("From a Computer")
            } footer: {
                Text("A big collection is quicker from a computer: sign in on the web and drop in your music folder. Songs in the iPhone's Music app can't be uploaded from here; iOS keeps them to that app.")
            }
        }
        .navigationTitle("Upload Music")
        .fileImporter(
            isPresented: Binding(get: { picking != nil }, set: { if !$0 { picking = nil } }),
            allowedContentTypes: picking == .folders ? [.folder] : [.audio],
            allowsMultipleSelection: true
        ) { result in
            guard case .success(let urls) = result else { return }
            let accessing = urls.map { $0.startAccessingSecurityScopedResource() }
            defer { for (url, ok) in zip(urls, accessing) where ok { url.stopAccessingSecurityScopedResource() } }
            let added = uploads.add(urls, serverId: server.id)
            notice = added == 0 ? String(localized: "No songs there. Songs are files like MP3, M4A, FLAC or Opus.") : nil
        }
    }
}

extension View {
    /// Upload Music for the active server, in a sheet with Done.
    func uploadMusicSheet(isPresented: Binding<Bool>) -> some View {
        modifier(UploadMusicSheet(isPresented: isPresented))
    }
}

private struct UploadMusicSheet: ViewModifier {
    @Environment(AppModel.self) private var model
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented) {
            if let server = model.activeServer {
                NavigationStack {
                    UploadMusicView(server: server)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { isPresented = false }
                                    .accessibilityIdentifier("upload.done.button")
                            }
                        }
                }
            }
        }
    }
}

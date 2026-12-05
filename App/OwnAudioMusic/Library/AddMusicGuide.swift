import MusicLibrary
import SwiftUI

/// How music gets onto an own.audio server: it has none of its own, the listener brings their
/// files, from this device or from a computer on the web. Nearly everyone who made an account
/// in the app left with an empty library and no idea where the music goes in (2026-12), so an
/// empty Home shows this, lit up, instead of a bare "library is empty"; Settings keeps it.
struct AddMusicGuide: View {
    @Environment(AppModel.self) private var model
    let server: ServerRecord
    /// On an empty Home the card draws the eye; in Settings it is plain.
    var highlighted = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var glowing = false
    @State private var isUploading = false

    private var web: URL { ServerSetup.ownAudioWebAddress(for: server.host) }
    private var uploadPage: URL { web.appending(path: "music/upload") }
    private var webName: String { web.host(percentEncoded: false) ?? web.absoluteString }

    private var uploadTitle: LocalizedStringKey {
        if Platform.isMac { return "Upload from This Mac" }
        return UIDevice.current.userInterfaceIdiom == .pad ? "Upload from This iPad" : "Upload from This iPhone"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            Label("Add Your Music", systemImage: "square.and.arrow.up.on.square")
                .font(.headline)
                .foregroundStyle(Theme.Colors.accent)
            Text("own.audio has no music of its own: you listen to your own files. Upload them once and they play on all your devices.")
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            Button { isUploading = true } label: {
                Label(uploadTitle, systemImage: "square.and.arrow.up")
                    .bold()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Theme.Spacing.xs)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.Colors.accent)
            .shadow(color: Theme.Colors.accent.opacity(highlighted && glowing ? 0.6 : 0), radius: 12)
            .disabled(!model.canUpload(serverId: server.id))
            .accessibilityIdentifier("addMusic.upload")
            Text("Songs, several at once, or whole album folders, from the Files app.")
                .font(.footnote)
                .foregroundStyle(Theme.Colors.muted)

            Divider()

            Text("Or from a computer")
                .font(.subheadline.bold())
            Text("Open \(webName) in a browser, sign in with this account, and under Music choose Add music. The quickest way for a big collection.")
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Theme.Spacing.sm) {
                Link(destination: uploadPage) {
                    Label("Open \(webName)", systemImage: "safari")
                        .frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("addMusic.open")
                ShareLink(item: uploadPage) {
                    Label("Send Link", systemImage: "paperplane")
                        .frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("addMusic.share")
            }
            .buttonStyle(.bordered)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            Text("Audiobooks go into own.audio Books, from your phone there too, or under Audiobooks on the web.")
                .font(.footnote)
                .foregroundStyle(Theme.Colors.muted)
        }
        .padding(Theme.Spacing.lg)
        .background {
            if highlighted {
                RoundedRectangle(cornerRadius: Theme.Radius.miniPlayer)
                    .fill(Theme.Colors.accent.opacity(0.08))
                    .strokeBorder(Theme.Colors.accent.opacity(0.5), lineWidth: 1.5)
            }
        }
        .onAppear {
            guard highlighted, !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) { glowing = true }
        }
        .uploadMusicSheet(isPresented: $isUploading)
        .accessibilityElement(children: .contain)
        // On an iPad the card keeps a readable width, in the middle.
        .frame(maxWidth: 640)
        .frame(maxWidth: .infinity)
    }
}

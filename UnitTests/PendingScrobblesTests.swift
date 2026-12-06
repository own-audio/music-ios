import Foundation
import MusicLibrary
import Testing

@testable import OwnAudioMusic

/// Listening sessions kept until they can be sent: what is kept and what goes to the server.
@Suite("Pending listening sessions")
@MainActor
struct PendingScrobblesTests {
    private let began = Date(timeIntervalSince1970: 1_791_000_000)

    @Test("a session goes as a play with its heard time, its end and how it ended")
    func sessionBecomesPlay() throws {
        let session = ListeningSessionTracker.Session(
            key: "server:t1", startedAt: began, endedAt: began + 95, heardSecs: 41.5, endedReason: .skipped
        )
        let entry = PendingScrobbles.Entry(session)
        #expect(entry.isSession == true)
        let edit = try #require(entry.edit(songId: "t1"))
        #expect(edit.itemId == "t1" && edit.madeAt == began + 95)
        #expect(edit.change == .played(startedAt: began, heardSecs: 41.5, endedReason: "skipped"))
        #expect(edit.clientId == entry.edit(songId: "t1")?.clientId, "the same id every time, so a resend counts once")
    }

    @Test("kept across launches, and entries from before sessions still read")
    func keptAcrossLaunches() throws {
        let defaults = try #require(UserDefaults(suiteName: "PendingScrobblesTests"))
        defaults.removePersistentDomain(forName: "PendingScrobblesTests")
        // As an earlier version wrote it: no session fields.
        let old = #"[{"trackId":"server:t0","startedAt":0,"heardSecs":120,"countedAt":130}]"#
        defaults.set(Data(old.utf8), forKey: "pending")
        let store = PendingScrobbles(defaults: defaults, key: "pending")
        #expect(store.all.first?.isSession == nil && store.all.first?.endedReason == nil)

        let session = ListeningSessionTracker.Session(key: "server:t1", startedAt: began, endedAt: began + 200, heardSecs: 200, endedReason: .completed)
        store.add(PendingScrobbles.Entry(session))
        let reread = PendingScrobbles(defaults: defaults, key: "pending").all
        #expect(reread.count == 2)
        #expect(reread.last == PendingScrobbles.Entry(session))
        defaults.removePersistentDomain(forName: "PendingScrobblesTests")
    }
}

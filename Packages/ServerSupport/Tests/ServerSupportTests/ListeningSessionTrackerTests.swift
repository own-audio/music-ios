import Foundation
import Testing

@testable import ServerSupport

@Suite("ListeningSessionTracker")
@MainActor
struct ListeningSessionTrackerTests {
    final class Clock {
        var time = Date(timeIntervalSince1970: 1_000_000)
        func advance(_ seconds: Double) { time += seconds }
    }

    private let began = Date(timeIntervalSince1970: 1_000_000)

    private func make() -> (ListeningSessionTracker, Clock, () -> [ListeningSessionTracker.Session]) {
        let clock = Clock()
        var sessions: [ListeningSessionTracker.Session] = []
        let tracker = ListeningSessionTracker(now: { clock.time }, send: { sessions.append($0) })
        return (tracker, clock, { sessions })
    }

    @Test("played to its end: completed, with the time heard")
    func completed() {
        let (tracker, clock, sessions) = make()
        tracker.started(key: "a", positionSecs: 0)
        clock.advance(200)
        tracker.stopped(key: "a", positionSecs: 200, .ended(.completed))
        #expect(sessions() == [.init(key: "a", startedAt: began, endedAt: began + 200, heardSecs: 200, endedReason: .completed)])
    }

    @Test("next, previous or a jump in the queue: skipped, however early")
    func skipped() {
        let (tracker, clock, sessions) = make()
        tracker.started(key: "a", positionSecs: 0)
        clock.advance(12)
        tracker.stopped(key: "a", positionSecs: 12, .ended(.skipped))
        #expect(sessions() == [.init(key: "a", startedAt: began, endedAt: began + 12, heardSecs: 12, endedReason: .skipped)])
    }

    @Test("stop: stopped")
    func stopped() {
        let (tracker, clock, sessions) = make()
        tracker.started(key: "a", positionSecs: 0)
        clock.advance(30)
        tracker.stopped(key: "a", positionSecs: 30, .ended(.stopped))
        #expect(sessions().map(\.endedReason) == [.stopped])
    }

    @Test("something else started in its place: replaced")
    func replaced() {
        let (tracker, clock, sessions) = make()
        tracker.started(key: "a", positionSecs: 0)
        clock.advance(40)
        tracker.stopped(key: "a", positionSecs: 40, .ended(.replaced))
        tracker.started(key: "b", positionSecs: 0)
        #expect(sessions().map(\.endedReason) == [.replaced])
        #expect(tracker.inProgress?.key == "b")
    }

    @Test("another track starting while one is paused replaces it")
    func startWhilePausedReplaces() {
        let (tracker, clock, sessions) = make()
        tracker.started(key: "a", positionSecs: 0)
        clock.advance(50)
        tracker.stopped(key: "a", positionSecs: 50, .paused)
        clock.advance(300)
        tracker.started(key: "b", positionSecs: 0)
        #expect(sessions() == [.init(key: "a", startedAt: began, endedAt: began + 350, heardSecs: 50, endedReason: .replaced)])
    }

    @Test("a pause neither ends the session nor counts as heard")
    func pauseIsNotHeard() {
        let (tracker, clock, sessions) = make()
        tracker.started(key: "a", positionSecs: 0)
        clock.advance(60)
        tracker.stopped(key: "a", positionSecs: 60, .paused)
        clock.advance(600)
        #expect(sessions().isEmpty)
        tracker.started(key: "a", positionSecs: 60)
        clock.advance(40)
        tracker.stopped(key: "a", positionSecs: 100, .ended(.skipped))
        #expect(sessions() == [.init(key: "a", startedAt: began, endedAt: began + 700, heardSecs: 100, endedReason: .skipped)])
    }

    @Test("a seek is not listening: only what played on either side counts")
    func seekIsNotHeard() {
        let (tracker, clock, sessions) = make()
        tracker.started(key: "a", positionSecs: 0)
        clock.advance(20)
        tracker.stopped(key: "a", positionSecs: 20, .seeked)
        tracker.started(key: "a", positionSecs: 180)
        clock.advance(20)
        tracker.stopped(key: "a", positionSecs: 200, .ended(.completed))
        #expect(sessions().map(\.heardSecs) == [40])
        #expect(sessions().map(\.endedReason) == [.completed])
    }

    @Test("heard time is the position moved, not the clock: a stall doesn't count")
    func stallIsNotHeard() {
        let (tracker, clock, sessions) = make()
        tracker.started(key: "a", positionSecs: 0)
        clock.advance(30)
        // Ten of those seconds went buffering.
        tracker.stopped(key: "a", positionSecs: 20, .ended(.skipped))
        #expect(sessions().map(\.heardSecs) == [20])
    }

    @Test("a jump the player didn't report as a seek doesn't count as heard")
    func unreportedJumpIsCapped() {
        let (tracker, clock, sessions) = make()
        tracker.started(key: "a", positionSecs: 0)
        clock.advance(10)
        tracker.stopped(key: "a", positionSecs: 150, .ended(.skipped))
        #expect(sessions().map(\.heardSecs) == [10 + ListeningSessionTracker.clockSlackSecs])
    }

    @Test("under three seconds is not reported")
    func tooShort() {
        let (tracker, clock, sessions) = make()
        tracker.started(key: "a", positionSecs: 0)
        clock.advance(2)
        tracker.stopped(key: "a", positionSecs: 2, .ended(.skipped))
        tracker.started(key: "b", positionSecs: 0)
        clock.advance(3)
        tracker.stopped(key: "b", positionSecs: 3, .ended(.skipped))
        #expect(sessions().map(\.key) == ["b"])
    }

    @Test("repeat-one: each time through is its own session")
    func repeatOne() {
        let (tracker, clock, sessions) = make()
        for _ in 0..<2 {
            tracker.started(key: "a", positionSecs: 0)
            clock.advance(60)
            tracker.stopped(key: "a", positionSecs: 60, .ended(.completed))
        }
        #expect(sessions().count == 2)
        #expect(sessions()[1].startedAt == began + 60)
    }

    @Test("a reload without a stop keeps the session and what played before it")
    func reloadKeepsSession() {
        let (tracker, clock, sessions) = make()
        tracker.started(key: "a", positionSecs: 0)
        clock.advance(30)
        tracker.started(key: "a", positionSecs: 30)
        clock.advance(30)
        tracker.stopped(key: "a", positionSecs: 60, .ended(.skipped))
        #expect(sessions().map(\.heardSecs) == [60])
    }

    @Test("ticks keep the open session up to date, to keep if the app is closed")
    func ticksUpdateInProgress() {
        let (tracker, clock, sessions) = make()
        tracker.started(key: "a", positionSecs: 0)
        clock.advance(15)
        tracker.tick(key: "a", positionSecs: 15)
        clock.advance(15)
        tracker.tick(key: "a", positionSecs: 30)
        #expect(sessions().isEmpty)
        #expect(tracker.inProgress == .init(key: "a", startedAt: began, endedAt: began + 30, heardSecs: 30))
        clock.advance(10)
        tracker.stopped(key: "a", positionSecs: 40, .ended(.completed))
        #expect(sessions().map(\.heardSecs) == [40])
        #expect(tracker.inProgress == nil)
    }

    @Test("a stop for another track is ignored")
    func otherTrackIgnored() {
        let (tracker, clock, sessions) = make()
        tracker.started(key: "a", positionSecs: 0)
        clock.advance(30)
        tracker.stopped(key: "b", positionSecs: 30, .ended(.skipped))
        #expect(sessions().isEmpty)
        #expect(tracker.inProgress?.key == "a")
    }
}

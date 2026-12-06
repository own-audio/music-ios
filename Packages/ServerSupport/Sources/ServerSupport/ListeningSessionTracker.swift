import Foundation

/// Turns the player's start and stop events into listening sessions: one per time a track is
/// listened to, from its start until it is played out, skipped, stopped or replaced, with how
/// much of it was heard.
///
/// Unlike `ScrobbleTracker` there is no threshold: a server that learns the listener's taste
/// from these wants the short skips too, since those are what tell it a song is not wanted.
/// Only sessions under three seconds are dropped — a tap through the queue, not listening.
///
/// Heard time is how far the position moved while playing, so pauses don't count and a seek
/// doesn't count as listening. The position may run ahead of the clock only by a little, which
/// keeps a jump the player didn't report as a seek from counting either.
@MainActor
public final class ListeningSessionTracker {
    public enum EndReason: String, Codable, Sendable {
        /// Played to its end.
        case completed
        /// The listener moved to another track in the queue (next, previous, a jump).
        case skipped
        /// Playback was stopped.
        case stopped
        /// Something else was started in its place.
        case replaced
    }

    /// Why audio stopped. A pause or a seek leaves the session open.
    public enum Stop: Equatable, Sendable {
        case paused
        case seeked
        case ended(EndReason)
    }

    public struct Session: Codable, Equatable, Sendable {
        /// Whatever the caller needs to send it (its track id).
        public let key: String
        public let startedAt: Date
        /// When it ended; for one still open, when it was last brought up to date.
        public var endedAt: Date
        public var heardSecs: Double
        /// Nil for a session whose end was never seen (the app was closed meanwhile).
        public var endedReason: EndReason?

        public init(key: String, startedAt: Date, endedAt: Date, heardSecs: Double, endedReason: EndReason? = nil) {
            self.key = key
            self.startedAt = startedAt
            self.endedAt = endedAt
            self.heardSecs = heardSecs
            self.endedReason = endedReason
        }

        /// Long enough to be listening rather than passing by.
        public var isWorthReporting: Bool { heardSecs >= ListeningSessionTracker.minimumHeardSecs }
    }

    public nonisolated static let minimumHeardSecs = 3.0
    /// How far the position may run ahead of the clock: a track's end is reported at its full
    /// length, a moment before the last of it has played.
    nonisolated static let clockSlackSecs = 2.0

    private struct Segment {
        let position: Double
        let at: Date
    }

    private let now: () -> Date
    private let send: (Session) -> Void
    private var session: Session?
    /// Set while audio plays: where and when it last started or was brought up to date.
    private var segment: Segment?

    public init(now: @escaping () -> Date = Date.init, send: @escaping (Session) -> Void) {
        self.now = now
        self.send = send
    }

    /// The session not yet ended, up to the last event or `tick`, to keep in case the app is
    /// closed before it ends.
    public var inProgress: Session? { session }

    /// Audio for `key` started or resumed at `positionSecs`.
    public func started(key: String, positionSecs: Double) {
        if session?.key == key {
            // Started again without a stop in between (the song reloaded after a change of
            // output): what played until now counts.
            accumulate(to: positionSecs)
        } else {
            if session != nil {
                accumulate(to: nil)
                end(.replaced)
            }
            session = Session(key: key, startedAt: now(), endedAt: now(), heardSecs: 0)
        }
        segment = Segment(position: positionSecs, at: now())
    }

    /// Audio for `key` stopped at `positionSecs`.
    public func stopped(key: String, positionSecs: Double, _ stop: Stop) {
        guard session?.key == key else { return }
        accumulate(to: positionSecs)
        segment = nil
        if case .ended(let reason) = stop { end(reason) }
    }

    /// Brings the open session up to date while it plays, so `inProgress` is close to the truth
    /// if the app is closed before it ends.
    public func tick(key: String, positionSecs: Double) {
        guard session?.key == key, segment != nil else { return }
        accumulate(to: positionSecs)
        segment = Segment(position: positionSecs, at: now())
    }

    /// Adds what played since the segment began. Without a position (another track started
    /// before this one reported its stop), the clock alone.
    private func accumulate(to positionSecs: Double?) {
        guard var current = session else { return }
        let time = now()
        if let segment {
            let elapsed = max(time.timeIntervalSince(segment.at), 0)
            let moved = positionSecs.map { $0 - segment.position } ?? elapsed
            current.heardSecs += min(max(moved, 0), elapsed + Self.clockSlackSecs)
        }
        current.endedAt = time
        session = current
    }

    private func end(_ reason: EndReason) {
        guard var current = session else { return }
        session = nil
        segment = nil
        current.endedReason = reason
        current.endedAt = now()
        if current.isWorthReporting { send(current) }
    }
}

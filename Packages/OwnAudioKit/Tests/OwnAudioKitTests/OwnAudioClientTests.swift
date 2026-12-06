import Foundation
import Testing

@testable import OwnAudioKit

@Suite("OwnAudioClient")
struct OwnAudioClientTests {
    private let host = URL(string: "https://music.example.com")!

    private func json(_ text: String, status: Int = 200, type: String = "application/json") -> MockURLProtocol.StubbedResponse {
        .init(statusCode: status, body: Data(text.utf8), headers: ["Content-Type": type])
    }

    private func tokenJSON(access: String = "a1", refresh: String = "r1") -> String {
        #"{"access_token":"\#(access)","token_type":"Bearer","expires_in":3600,"refresh_token":"\#(refresh)","scope":"library:read playback"}"#
    }

    private func form(_ request: URLRequest) -> [String: String] {
        let body = request.httpBody ?? request.httpBodyStream.map { stream -> Data in
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                data.append(buffer, count: n)
            }
            return data
        } ?? Data()
        var out: [String: String] = [:]
        for pair in String(decoding: body, as: UTF8.self).split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? "" }
            if parts.count == 2 { out[parts[0]] = parts[1] }
        }
        return out
    }

    actor Kept: TokenKeeper {
        var saved: [Tokens?] = []
        func save(_ tokens: Tokens?) async { saved.append(tokens) }
    }

    // MARK: - Before signing in

    @Test("discovery finds the v2 API")
    func discovery() async throws {
        let mock = await MockURLProtocol.makeStubbedSession { request in
            #expect(request.url?.path == "/.well-known/own-audio")
            return json(#"{"id":"s1","name":"own.audio","edition":"core","version":"1.0.0-beta.7","api":[{"version":1,"path":"/api/v1","revision":8,"status":"stable"},{"version":2,"path":"/api/v2","revision":0,"status":"draft"}],"auth":{"password":true,"providers":["google"],"device_grant":true,"totp":true,"password_reset":false},"modules":{},"addresses":[{"url":"https://music.example.com","scope":"public"}],"limits":{"list_limit_default":100,"list_limit_max":500,"upload_max_bytes":5368709120,"batch_max":500}}"#)
        }
        let d = try await OwnAudioClient.discover(host: host, session: mock.urlSession)
        #expect(d.v2?.path == "/api/v2")
        #expect(d.auth.providers == ["google"])
        #expect(d.limits.listLimitMax == 500)
    }

    @Test("password sign-in is a form, answered with tokens")
    func signIn() async throws {
        let mock = await MockURLProtocol.makeStubbedSession { _ in json(tokenJSON()) }
        let tokens = try await OwnAudioClient.signIn(host: host, email: "a@example.com", password: "p w&", device: .init(name: "Phone"), session: mock.urlSession)
        let sent = await mock.requestLog().first!
        #expect(sent.url?.path == "/api/v2/auth/token")
        #expect(sent.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        let fields = form(sent)
        #expect(fields["grant_type"] == "password")
        #expect(fields["username"] == "a@example.com")
        #expect(fields["password"] == "p w&")
        #expect(tokens.accessToken == "a1")
        #expect(abs(tokens.expiresAt.timeIntervalSinceNow - 3600) < 5)
    }

    @Test("two-factor: the first step asks for the code")
    func twoFactor() async throws {
        let mock = await MockURLProtocol.makeStubbedSession { _ in
            json(#"{"type":"urn:own-audio:problem:mfa_required","title":"Forbidden","status":403,"code":"mfa_required","error":"mfa_required","mfa_token":"m1","mfa_methods":["totp","recovery"]}"#,
                 status: 403, type: "application/problem+json")
        }
        await #expect(throws: OwnAudioError.twoFactorRequired(mfaToken: "m1", methods: ["totp", "recovery"])) {
            _ = try await OwnAudioClient.signIn(host: host, email: "a", password: "b", device: .init(name: "Phone"), session: mock.urlSession)
        }
    }

    @Test("a wrong password is invalid_grant")
    func wrongPassword() async throws {
        let mock = await MockURLProtocol.makeStubbedSession { _ in
            json(#"{"type":"urn:own-audio:problem:invalid_grant","title":"Bad Request","status":400,"code":"invalid_grant","error":"invalid_grant"}"#, status: 400, type: "application/problem+json")
        }
        do {
            _ = try await OwnAudioClient.signIn(host: host, email: "a", password: "b", device: .init(name: "Phone"), session: mock.urlSession)
            Issue.record("expected an error")
        } catch OwnAudioError.problem(let p) {
            #expect(p.code == "invalid_grant")
        }
    }

    // MARK: - Tokens

    @Test("a 401 is answered with one refresh and one retry; the rotated tokens are kept")
    func refreshOn401() async throws {
        let mock = await MockURLProtocol.makeStubbedSession { request in
            if request.url?.path == "/api/v2/auth/token" { return json(tokenJSON(access: "a2", refresh: "r2")) }
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer a1" {
                return json(#"{"type":"urn:own-audio:problem:unauthorized","title":"Unauthorized","status":401,"code":"unauthorized"}"#, status: 401)
            }
            return json(#"{"id":"u1","email":"a@example.com","display_name":"A","family":{"id":"f1","role":"admin","can_upload":true}}"#)
        }
        let kept = Kept()
        let session = TokenSession(Tokens(accessToken: "a1", refreshToken: "r1", expiresAt: Date().addingTimeInterval(3000), scope: ""), keeper: kept)
        let client = OwnAudioClient(host: host, tokens: session, session: mock.urlSession)
        let me = try await client.me()
        #expect(me.family.role == "admin")
        #expect(await session.current?.refreshToken == "r2")
        let saved = await kept.saved
        #expect(saved.compactMap { $0?.refreshToken } == ["r2"])
    }

    @Test("requests that find the token expired share one refresh")
    func singleFlightRefresh() async throws {
        let mock = await MockURLProtocol.makeStubbedSession { request in
            if request.url?.path == "/api/v2/auth/token" {
                try await Task.sleep(for: .milliseconds(100))
                return json(tokenJSON(access: "a2", refresh: "r2"))
            }
            return json(#"{"items":[]}"#)
        }
        let session = TokenSession(Tokens(accessToken: "a1", refreshToken: "r1", expiresAt: Date().addingTimeInterval(-10), scope: ""))
        let client = OwnAudioClient(host: host, tokens: session, session: mock.urlSession)
        async let one = client.genres()
        async let two = client.genres()
        async let three = client.genres()
        _ = try await (one, two, three)
        let refreshes = await mock.requestLog().filter { $0.url?.path == "/api/v2/auth/token" }
        #expect(refreshes.count == 1)
        let bearers = await mock.requestLog().compactMap { $0.value(forHTTPHeaderField: "Authorization") }
        #expect(bearers.allSatisfy { $0 == "Bearer a2" })
    }

    @Test("a refused refresh signs out")
    func refusedRefresh() async throws {
        let mock = await MockURLProtocol.makeStubbedSession { _ in
            json(#"{"type":"urn:own-audio:problem:invalid_grant","title":"Bad Request","status":400,"code":"invalid_grant"}"#, status: 400)
        }
        let kept = Kept()
        let session = TokenSession(Tokens(accessToken: "a1", refreshToken: "r1", expiresAt: Date().addingTimeInterval(-10), scope: ""), keeper: kept)
        let client = OwnAudioClient(host: host, tokens: session, session: mock.urlSession)
        await #expect(throws: OwnAudioError.signedOut) { _ = try await client.me() }
        #expect(await session.current == nil)
        let saved = await kept.saved
        #expect(saved.count == 1 && saved.first! == nil)
    }

    // MARK: - Records

    @Test("a page of tracks decodes, times with fractions included")
    func tracksPage() async throws {
        let mock = await MockURLProtocol.makeStubbedSession { request in
            #expect(request.url?.query?.contains("include=albums") == true)
            return json(#"{"items":[{"id":"t1","title":"One","album_id":"al1","recording_id":null,"credits":[{"contributor_id":"c1","role":"artist","position":0,"join_phrase":" feat. "},{"contributor_id":"c2","role":"featured","position":1,"join_phrase":""}],"genre_ids":["g1"],"disc_number":1,"track_number":3,"duration_ms":180000,"visibility":"family","owner_id":"u1","source":"upload","content_type":"audio/flac","size_bytes":123,"image":null,"created_at":"2026-10-11T12:00:00.123456Z","updated_at":"2026-10-11T12:00:00Z"}],"next":"abc","included":{"albums":[{"id":"al1","title":"A","credits":[],"release_group_id":"rg1","release_date":null,"country":null,"label":null,"barcode":null,"is_compilation":false,"musicbrainz_release_id":null,"track_count":1,"duration_ms":180000,"disc_count":1,"image":null,"created_at":"2026-10-11T12:00:00Z"}]}}"#)
        }
        let client = OwnAudioClient(host: host, tokens: TokenSession(Tokens(accessToken: "a", refreshToken: "r", expiresAt: .distantFuture, scope: "")), session: mock.urlSession)
        let page = try await client.tracks(include: ["albums"])
        #expect(page.items.first?.credits.map(\.role) == ["artist", "featured"])
        #expect(page.items.first?.durationMs == 180000)
        #expect(page.next == "abc")
        #expect(page.included?.albums?.first?.releaseGroupId == "rg1")
    }

    @Test("progress goes as snake_case JSON")
    func progressBody() async throws {
        let mock = await MockURLProtocol.makeStubbedSession { _ in
            json(#"{"progress":{"kind":"track","id":"t1","position_ms":30000,"finished":false,"updated_at":"2026-10-11T12:00:00Z"},"applied":true}"#)
        }
        let client = OwnAudioClient(host: host, tokens: TokenSession(Tokens(accessToken: "a", refreshToken: "r", expiresAt: .distantFuture, scope: "")), session: mock.urlSession)
        let answer = try await client.saveProgress(.track, id: "t1", positionMs: 30000)
        #expect(answer.applied)
        let sent = await mock.requestLog().first!
        #expect(sent.httpMethod == "PUT")
        #expect(sent.url?.path == "/api/v2/me/progress/track/t1")
    }

    @Test("offline changes go as one push, each change snake_case, answered in order")
    func push() async throws {
        let mock = await MockURLProtocol.makeStubbedSession { _ in
            json(#"[{"client_id":"f1","status":"ok"},{"client_id":"p1","status":"duplicate"}]"#)
        }
        let client = OwnAudioClient(host: host, tokens: TokenSession(Tokens(accessToken: "a", refreshToken: "r", expiresAt: .distantFuture, scope: "")), session: mock.urlSession)
        let at = Date(timeIntervalSince1970: 1_791_000_000)
        let results = try await client.push([
            .favourite(.album, id: "al1", false, at: at, clientId: "f1"),
            .play(Play(clientId: "p1", kind: .track, id: "t1", startedAt: at, endedAt: at.addingTimeInterval(200), listenedMs: 190_000, deviceKind: "ios", endedReason: "skipped")),
        ])
        #expect(results.map(\.status) == ["ok", "duplicate"])
        let sent = await mock.requestLog().first!
        #expect(sent.url?.path == "/api/v2/sync/push")
        let body = try #require(sent.httpBody ?? sent.httpBodyStream.map { stream -> Data in
            stream.open(); defer { stream.close() }
            var data = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; data.append(buffer, count: n) }
            return data
        })
        let changes = try #require((try JSONSerialization.jsonObject(with: body) as? [String: Any])?["changes"] as? [[String: Any]])
        #expect(changes[0]["op"] as? String == "unfavourite" && changes[0]["kind"] as? String == "album")
        #expect(changes[0]["rating"] == nil, "what a change doesn't have is left out")
        #expect(changes[1]["listened_ms"] as? Int == 190_000 && changes[1]["client_id"] as? String == "p1")
        #expect(changes[1]["ended_reason"] as? String == "skipped" && changes[1]["device_kind"] as? String == "ios")
    }

    @Test("an iPhone app on a Mac, or a Catalyst build, reports plays as macos")
    func deviceKind() {
        #expect(DeviceKind.kind(isiOSAppOnMac: false, isMacCatalystApp: false) == "ios")
        #expect(DeviceKind.kind(isiOSAppOnMac: true, isMacCatalystApp: false) == "macos")
        #expect(DeviceKind.kind(isiOSAppOnMac: false, isMacCatalystApp: true) == "macos")
    }

    @Test("event stream: fields until a blank line, comments skipped, CRLF too")
    func eventStream() {
        var parser = EventStreamParser()
        let text = ": keep-alive\n\nevent: library\nid: 41\ndata: {\"seq\":41}\n\r\nevent: library\r\nid: 42\r\ndata: a\r\ndata: b\r\n\r\n"
        let events = Array(text.utf8).compactMap { parser.feed($0) }
        #expect(events == [
            LiveEvent(type: "library", id: "41", data: #"{"seq":41}"#),
            LiveEvent(type: "library", id: "42", data: "a\nb"),
        ])
    }

    @Test("events: the stream's library events arrive, with the bearer and Last-Event-ID")
    func events() async throws {
        let mock = await MockURLProtocol.makeStubbedSession { request in
            #expect(request.value(forHTTPHeaderField: "Last-Event-ID") == "40")
            return .init(statusCode: 200, body: Data("event: library\nid: 41\ndata: {\"seq\":41}\n\n".utf8), headers: ["Content-Type": "text/event-stream"])
        }
        let client = OwnAudioClient(host: host, tokens: TokenSession(Tokens(accessToken: "a", refreshToken: "r", expiresAt: .distantFuture, scope: "")), session: mock.urlSession)
        var received: [LiveEvent] = []
        let opened = OpenCount()
        for try await event in client.events(lastEventId: "40", onOpen: { opened.add() }) { received.append(event) }
        #expect(received.map(\.id) == ["41"])
        #expect(opened.value == 1, "the caller hears that the stream is open")
        #expect(await mock.requestLog().first?.value(forHTTPHeaderField: "Authorization") == "Bearer a")
    }

    @Test("playlists, search, random, plays and lyrics: paths, bodies and answers")
    func lists() async throws {
        let track = #"{"id":"t1","title":"One","album_id":null,"recording_id":null,"credits":[],"genre_ids":[],"disc_number":null,"track_number":null,"duration_ms":1000,"visibility":"family","owner_id":"u1","content_type":null,"size_bytes":null,"image":null,"created_at":"2026-10-11T12:00:00Z","updated_at":"2026-10-11T12:00:00Z"}"#
        let playlist = #"{"id":"p1","name":"Road","description":null,"visibility":"private","owner_id":"u1","track_count":1,"duration_ms":1000,"image":null,"created_at":"2026-10-11T12:00:00Z","updated_at":"2026-10-11T12:00:00Z"}"#
        let mock = await MockURLProtocol.makeStubbedSession { request in
            switch (request.httpMethod ?? "GET", request.url?.path ?? "") {
            case ("GET", "/api/v2/playlists"): return json(#"{"items":[\#(playlist)]}"#)
            case ("GET", "/api/v2/playlists/p1/entries"): return json(#"{"items":[{"id":"e1","position":1,"added_at":"2026-10-11T12:00:00Z","track":\#(track)}]}"#)
            case ("POST", "/api/v2/playlists"), ("POST", "/api/v2/playlists/p1/entries"): return json(playlist, status: 200)
            case ("DELETE", _), ("PUT", "/api/v2/playlists/p1/entries/order"): return .init(statusCode: 204, body: Data())
            case ("GET", "/api/v2/search"): return json(#"{"artists":[],"albums":[],"tracks":[\#(track)]}"#)
            case ("GET", "/api/v2/tracks/random"): return json(#"{"items":[\#(track)]}"#)
            case ("GET", "/api/v2/me/played"): return json(#"{"items":[{"kind":"album","id":"a1","play_count":3,"last_played_at":"2026-10-11T12:00:00Z"}]}"#)
            case ("GET", "/api/v2/tracks/t1/lyrics"): return json(#"{"text":"[00:01.00]Hi","synced":true,"lines":[{"start_ms":1000,"text":"Hi"}]}"#)
            default: return json("{}", status: 404)
            }
        }
        let client = OwnAudioClient(host: host, tokens: TokenSession(Tokens(accessToken: "a", refreshToken: "r", expiresAt: .distantFuture, scope: "")), session: mock.urlSession)
        #expect(try await client.playlists().items.first?.trackCount == 1)
        #expect(try await client.playlistEntries(id: "p1").items.first?.track.id == "t1")
        _ = try await client.createPlaylist(name: "Road", trackIds: ["t1"])
        _ = try await client.addToPlaylist(id: "p1", trackIds: ["t2"])
        try await client.removeFromPlaylist(id: "p1", entryId: "e1")
        try await client.orderPlaylist(id: "p1", entryIds: ["e2", "e1"])
        try await client.deletePlaylist(id: "p1")
        #expect(try await client.search("one").tracks.map(\.id) == ["t1"])
        #expect(try await client.randomTracks(limit: 5).items.count == 1)
        #expect(try await client.played(.album, order: "most").items.first?.playCount == 3)
        let words = try await client.lyrics(trackId: "t1")
        #expect(words.synced && words.lines.first?.startMs == 1000)

        let log = await mock.requestLog()
        let made = try #require(log.first { $0.httpMethod == "POST" && $0.url?.path == "/api/v2/playlists" })
        let body = try JSONSerialization.jsonObject(with: made.httpBody ?? bodyOf(made)) as? [String: Any]
        #expect(body?["track_ids"] as? [String] == ["t1"] && body?["name"] as? String == "Road")
        let played = try #require(log.first { $0.url?.path == "/api/v2/me/played" })
        #expect(played.url?.query?.contains("order=most") == true && played.url?.query?.contains("kind=album") == true)
    }

    private func bodyOf(_ request: URLRequest) -> Data {
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var data = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; data.append(buffer, count: n) }
        return data
    }

    @Test("a smart rule goes as the server's rule: snake_case, its limit kinds, nothing unset")
    func smartRuleShape() throws {
        var rule = SmartRule()
        rule.filters.playedByOthersNotMe = true
        rule.filters.genres = .init(include: ["jazz"])
        rule.limit = .minutes(90)
        rule.arc = .warmupSustainCooldown
        rule.sort = .leastRecentlyPlayed
        let json = try JSONSerialization.jsonObject(with: JSONEncoder.ownAudio.encode(rule)) as? [String: Any]
        let filters = json?["filters"] as? [String: Any]
        #expect(filters?["played_by_others_not_me"] as? Bool == true)
        #expect((filters?["genres"] as? [String: Any])?["include"] as? [String] == ["jazz"])
        #expect(filters?["bpm"] == nil && filters?["min_rating"] == nil, "what is not set is not sent")
        #expect(json?["limit"] as? [String: AnyHashable] == ["kind": "duration", "minutes": 90])
        #expect(json?["arc"] as? String == "warmup-sustain-cooldown" && json?["sort"] as? String == "least-recently-played")
        #expect((json?["sequence"] as? [String: Any])?["max_per_artist"] as? Int == 2)

        let server = #"{"arc":"none","filters":{"not_played_days":365,"starred":true},"limit":{"kind":"count","n":50},"sequence":{"max_per_artist":2,"no_consecutive_artist":true},"sort":"weighted-random"}"#
        let decoded = try JSONDecoder.ownAudio.decode(SmartRule.self, from: Data(server.utf8))
        #expect(decoded.filters.notPlayedDays == 365 && decoded.filters.starred == true && decoded.limit == .count(50))
        #expect(try JSONDecoder.ownAudio.decode(SmartRule.self, from: Data("{}".utf8)) == SmartRule(), "a rule with nothing set is the defaults")
    }

    @Test("snapshot lines: begin, record, end")
    func snapshotLines() throws {
        guard case .begin(let c)? = try OwnAudioClient.snapshotLine(#"{"type":"begin","cursor":"c1"}"#) else { Issue.record("begin"); return }
        #expect(c == "c1")
        guard case .record(let kind, let id, let record)? = try OwnAudioClient.snapshotLine(#"{"type":"record","kind":"favourite.track","id":"t1","record":{"kind":"track","id":"t1","created_at":"2026-10-11T12:00:00Z"}}"#) else {
            Issue.record("record"); return
        }
        #expect(kind == "favourite.track" && id == "t1")
        let change = Change(kind: kind, id: id, op: "upsert", record: record)
        #expect(try change.decode(Favourite.self)?.id == "t1")
        guard case .end? = try OwnAudioClient.snapshotLine(#"{"type":"end","cursor":"c1"}"#) else { Issue.record("end"); return }
    }
}

private final class OpenCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}

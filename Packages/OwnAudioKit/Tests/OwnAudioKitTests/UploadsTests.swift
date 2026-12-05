import Foundation
import Testing

@testable import OwnAudioKit

@Suite("Songs from this device")
struct UploadsTests {
    private let host = URL(string: "https://music.example.com")!

    private func client(_ session: URLSession) -> OwnAudioClient {
        OwnAudioClient(host: host, tokens: TokenSession(Tokens(accessToken: "a", refreshToken: "r", expiresAt: .distantFuture, scope: "")), session: session)
    }

    private static func json(_ request: URLRequest) throws -> [String: Any] {
        let data = request.httpBody ?? request.httpBodyStream.map { stream -> Data in
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            return data
        } ?? Data()
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("a link for a song, then the song from it, keeping the folder's shape and the retry key")
    func uploadAndTrack() async throws {
        let mock = await MockURLProtocol.makeStubbedSession { request in
            switch (request.httpMethod ?? "", request.url?.path ?? "") {
            case ("POST", "/api/v2/uploads"):
                return .init(statusCode: 201, body: Data(#"{"upload_id":"fam/music/u1/a.flac","url":"https://s3.example.com/put?sig=1","method":"PUT","headers":{"Content-Type":"audio/flac"},"expires_at":"2026-12-05T21:00:00Z"}"#.utf8))
            case ("POST", "/api/v2/tracks"):
                return .init(statusCode: 201, body: Data(#"{"id":"t9","title":"Song"}"#.utf8))
            default:
                return .init(statusCode: 404, body: Data())
            }
        }
        let api = client(mock.urlSession)
        let link = try await api.createTrackUpload(filename: "01 Song.flac", contentType: "audio/flac", sizeBytes: 1234)
        #expect(link.uploadId == "fam/music/u1/a.flac")
        #expect(link.method == "PUT")
        #expect(link.headers == ["Content-Type": "audio/flac"])
        let id = try await api.createTrack(NewTrack(uploadId: link.uploadId, filename: "01 Song.flac", visibility: "family", path: "Music/Album/01 Song.flac"), idempotencyKey: "job-1")
        #expect(id == "t9")

        let log = await mock.requestLog()
        let asked = try Self.json(log[0])
        #expect(asked["kind"] as? String == "track")
        #expect(asked["size_bytes"] as? Int == 1234)
        #expect(asked["content_type"] as? String == "audio/flac")
        let made = try Self.json(log[1])
        #expect(made["upload_id"] as? String == "fam/music/u1/a.flac")
        #expect(made["path"] as? String == "Music/Album/01 Song.flac")
        #expect(made["visibility"] as? String == "family")
        #expect(log[1].value(forHTTPHeaderField: "Idempotency-Key") == "job-1")
    }
}

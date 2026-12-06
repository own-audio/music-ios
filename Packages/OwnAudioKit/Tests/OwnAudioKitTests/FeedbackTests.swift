import Foundation
import Testing

@testable import OwnAudioKit

@Suite("Feedback")
struct FeedbackTests {
    private let host = URL(string: "https://music.example.com")!

    private static func body(_ request: URLRequest) -> Data {
        request.httpBody ?? request.httpBodyStream.map { stream -> Data in
            stream.open(); defer { stream.close() }
            var data = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; data.append(buffer, count: n) }
            return data
        } ?? Data()
    }

    @Test("a dislike is a PUT of the value dislike on the track")
    func dislike() async throws {
        let mock = await MockURLProtocol.makeStubbedSession { _ in .init(statusCode: 204, body: Data(), headers: [:]) }
        let tokens = TokenSession(Tokens(accessToken: "a", refreshToken: "r", expiresAt: .distantFuture, scope: ""))
        let client = OwnAudioClient(host: host, tokens: tokens, session: mock.urlSession)
        try await client.dislike(trackId: "t1")
        let sent = try #require(await mock.requestLog().first)
        #expect(sent.httpMethod == "PUT")
        #expect(sent.url?.path == "/api/v2/me/feedback/track/t1")
        let json = try #require(try JSONSerialization.jsonObject(with: Self.body(sent)) as? [String: Any])
        #expect(json["value"] as? String == "dislike")
    }
}

import Foundation

/// `POST /uploads`: a signed link to put one file straight into storage, then named in
/// `POST /tracks`. Copied from the books app (the apps share no package).
public struct UploadLink: Decodable, Sendable, Equatable {
    public let uploadId: String
    public let url: URL
    public let method: String
    /// Part of the signature: the PUT sends exactly these.
    public let headers: [String: String]
    public let expiresAt: Date
}

/// `POST /tracks`: a song from an uploaded file. The server reads the tags from the file;
/// what is set here only overrides them.
public struct NewTrack: Encodable, Sendable, Equatable {
    public var uploadId: String
    /// The file's own name: the title when the tags have none.
    public var filename: String
    /// `private` (the default) or `family`.
    public var visibility: String?
    /// Where it goes in the own.audio folder, `Music/Album/01 Song.flac`; a picked folder
    /// keeps its shape this way. Without one the server picks a place from the tags.
    public var path: String?

    public init(uploadId: String, filename: String, visibility: String?, path: String?) {
        self.uploadId = uploadId
        self.filename = filename
        self.visibility = visibility
        self.path = path
    }
}

extension OwnAudioClient {
    /// A link for one song; `sizeBytes` must be exact, the server refuses anything else.
    public func createTrackUpload(filename: String, contentType: String, sizeBytes: Int64) async throws -> UploadLink {
        struct Body: Encodable { let kind: String; let filename: String; let contentType: String; let sizeBytes: Int64 }
        return try await call("POST", "uploads", body: Body(kind: "track", filename: filename, contentType: contentType, sizeBytes: sizeBytes))
    }

    /// The song once its file is in storage; its id. `idempotencyKey` makes a retry answer the
    /// same song rather than make a second one.
    public func createTrack(_ track: NewTrack, idempotencyKey: String) async throws -> String {
        struct Made: Decodable { let id: String }
        let made: Made = try await call("POST", "tracks", body: track, idempotencyKey: idempotencyKey)
        return made.id
    }
}

import Foundation
import Testing

@testable import MusicLibrary

@Suite("Songs picked in the Files app")
struct UploadPickingTests {
    private func tree(_ files: [String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("picking-\(UUID().uuidString)", isDirectory: true)
        for file in files {
            let url = root.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        return root
    }

    @Test("a folder is walked down in album order; covers, notes and hidden files stay behind")
    func folder() throws {
        let root = try tree([
            "Album/CD2/01 Later.flac", "Album/CD1/10 Ten.mp3", "Album/CD1/2 Two.MP3", "Album/CD1/cover.jpg",
            "Album/notes.txt", "Album/.DS_Store", "Album/.hidden/01 Secret.mp3", "Album/CD1/.03 Three.m4a.icloud",
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let found = UploadPicking.songs(in: [root.appendingPathComponent("Album")])
        #expect(found.map(\.relativePath) == ["CD1/2 Two.MP3", "CD1/.03 Three.m4a.icloud", "CD1/10 Ten.mp3", "CD2/01 Later.flac"])
        #expect(found.map(\.fileName) == ["2 Two.MP3", "03 Three.m4a", "10 Ten.mp3", "01 Later.flac"])
        #expect(found.allSatisfy { $0.rootIndex == 0 })
    }

    @Test("picked files are themselves, in the order picked; anything not audio is left out")
    func files() throws {
        let root = try tree(["b.flac", "a.opus", "readme.pdf"])
        defer { try? FileManager.default.removeItem(at: root) }
        let picked = ["b.flac", "readme.pdf", "a.opus"].map { root.appendingPathComponent($0) }
        let found = UploadPicking.songs(in: picked)
        #expect(found == [
            .init(rootIndex: 0, relativePath: "", fileName: "b.flac"),
            .init(rootIndex: 2, relativePath: "", fileName: "a.opus"),
        ])
    }
}

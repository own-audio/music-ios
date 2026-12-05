import Foundation

/// Which of the files and folders picked in the Files app are songs to upload: every audio
/// file, the folders walked all the way down, in album order. The same extensions as the web
/// app's upload, so both take the same files.
public enum UploadPicking {
    public static let audioExtensions: Set<String> = ["mp3", "m4a", "m4b", "ogg", "opus", "flac", "wav", "aac", "wma", "webm", "aif", "aiff", "alac"]

    /// One song found: the picked item it came from and where below it, `""` for a picked file.
    public struct Found: Equatable, Sendable {
        public let rootIndex: Int
        public let relativePath: String
        public let fileName: String

        public init(rootIndex: Int, relativePath: String, fileName: String) {
            self.rootIndex = rootIndex
            self.relativePath = relativePath
            self.fileName = fileName
        }
    }

    public static func isAudio(_ name: String) -> Bool {
        audioExtensions.contains((realName(name) as NSString).pathExtension.lowercased())
    }

    /// iCloud Drive lists a file not yet on the device as `.Name.ext.icloud`; reading it
    /// through a file coordinator brings the real one.
    public static func realName(_ name: String) -> String {
        guard name.hasPrefix("."), name.hasSuffix(".icloud") else { return name }
        return String(name.dropFirst().dropLast(".icloud".count))
    }

    /// The songs in `roots`: a picked file as itself, a picked folder walked down. Hidden files
    /// other than iCloud's placeholders are skipped. Album order: by folder, then by name, the
    /// way the files sit on disk ("01 …" before "02 …", "2" before "10").
    public static func songs(in roots: [URL], fileManager: FileManager = .default) -> [Found] {
        var found: [Found] = []
        for (index, root) in roots.enumerated() {
            var isFolder: ObjCBool = false
            guard fileManager.fileExists(atPath: root.path, isDirectory: &isFolder) else { continue }
            if !isFolder.boolValue {
                if isAudio(root.lastPathComponent) {
                    found.append(Found(rootIndex: index, relativePath: "", fileName: realName(root.lastPathComponent)))
                }
                continue
            }
            var inFolder: [Found] = []
            let base = root.standardizedFileURL.resolvingSymlinksInPath().pathComponents
            let walker = fileManager.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsPackageDescendants])
            while let url = walker?.nextObject() as? URL {
                let name = url.lastPathComponent
                let placeholder = realName(name) != name
                if name.hasPrefix("."), !placeholder {
                    if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { walker?.skipDescendants() }
                    continue
                }
                guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true, isAudio(name) else { continue }
                let parts = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents.dropFirst(base.count)
                inFolder.append(Found(rootIndex: index, relativePath: parts.joined(separator: "/"), fileName: realName(name)))
            }
            inFolder.sort { lhs, rhs in
                let l = (lhs.relativePath as NSString).deletingLastPathComponent, r = (rhs.relativePath as NSString).deletingLastPathComponent
                if l != r { return l.localizedStandardCompare(r) == .orderedAscending }
                return lhs.fileName.localizedStandardCompare(rhs.fileName) == .orderedAscending
            }
            found += inFolder
        }
        return found
    }
}

import Foundation

public struct FolderScanner: Sendable {
    public static func containsDirectory(_ urls: [URL]) -> Bool {
        let fm = FileManager.default
        return urls.contains { url in
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }
    }

    public static let supportedVideoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "webm", "ts", "mts"
    ]

    public static func scanMediaURLs(
        from urls: [URL],
        includeSubdirectories: Bool = false,
        preserveInputOrder: Bool = false
    ) -> [URL] {
        let fm = FileManager.default
        let videoExts = supportedVideoExtensions
        let audioExts = MediaInfo.supportedAudioExtensions

        var collected: [URL] = []
        var seenPaths = Set<String>()

        func appendIfSupported(_ url: URL) {
            let standardized = url.standardizedFileURL
            let name = standardized.lastPathComponent
            guard !name.hasPrefix(".") else { return }
            let ext = standardized.pathExtension.lowercased()
            guard videoExts.contains(ext) || audioExts.contains(ext) else { return }
            guard seenPaths.insert(standardized.path).inserted else { return }
            collected.append(standardized)
        }

        for rawURL in urls {
            let url = rawURL.standardizedFileURL
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }

            if !isDir.boolValue {
                appendIfSupported(url)
                continue
            }

            if includeSubdirectories {
                let options: FileManager.DirectoryEnumerationOptions = [.skipsHiddenFiles, .skipsPackageDescendants]
                guard let enumerator = fm.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
                    options: options
                ) else { continue }

                var dirFiles: [URL] = []
                for case let childURL as URL in enumerator {
                    let name = childURL.lastPathComponent
                    if name.hasPrefix(".fastcut-") {
                        enumerator.skipDescendants()
                        continue
                    }
                    let values = try? childURL.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
                    if values?.isDirectory == true {
                        continue
                    }
                    if values?.isRegularFile == true {
                        dirFiles.append(childURL)
                    }
                }
                dirFiles.sort { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                for child in dirFiles { appendIfSupported(child) }
            } else {
                guard let contents = try? fm.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
                    options: [.skipsHiddenFiles]
                ) else { continue }

                let sorted = contents.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                for childURL in sorted {
                    let values = try? childURL.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
                    if values?.isDirectory == true { continue }
                    appendIfSupported(childURL)
                }
            }
        }

        let videos = collected.filter { videoExts.contains($0.pathExtension.lowercased()) }
        let filtered = videos.isEmpty ? collected : videos

        if preserveInputOrder {
            return filtered
        }

        return filtered.sorted { lhs, rhs in
            let cmp = lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent)
            if cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            return lhs.path < rhs.path
        }
    }

    public static func fallbackFileDate(for url: URL) -> Date? {
        let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        return values?.creationDate ?? values?.contentModificationDate
    }
}

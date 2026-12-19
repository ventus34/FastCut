import Darwin
import Foundation

enum OutputFiles {
    private struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t

        init?(url: URL, followSymlinks: Bool = true) {
            var info = stat()
            let result = url.withUnsafeFileSystemRepresentation { path in
                guard let path else { return Int32(-1) }
                return followSymlinks ? stat(path, &info) : lstat(path, &info)
            }
            guard result == 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
        }
    }

    static func sameFile(_ first: URL, _ second: URL) -> Bool {
        if first.standardizedFileURL == second.standardizedFileURL { return true }
        guard let firstIdentity = Identity(url: first) else { return false }
        return firstIdentity == Identity(url: second)
    }

    static func firstExisting(_ urls: [URL]) -> URL? {
        urls.first { Identity(url: $0, followSymlinks: false) != nil }
    }

    static func requireAvailable(_ urls: [URL], protecting sources: [URL]) throws {
        for url in urls {
            try protectSources(sources, from: url)
        }
        if let collision = firstExisting(urls) {
            throw StreamCopyExportError.destinationExists(collision)
        }
    }

    static func publish(
        _ artifact: URL, to destination: URL, protecting sources: [URL], allowOverwrite: Bool = true
    ) throws {
        try Task.checkCancellation()
        try protectSources(sources, from: destination)

        if !allowOverwrite {
            if let collision = firstExisting([destination]) {
                throw StreamCopyExportError.destinationExists(collision)
            }
            try moveNewFile(artifact, to: destination)
            return
        }

        let files = FileManager.default
        var isDirectory: ObjCBool = false
        if files.fileExists(atPath: destination.path, isDirectory: &isDirectory) {
            guard !isDirectory.boolValue else {
                throw StreamCopyExportError.destinationPublishFailed("“\(destination.lastPathComponent)” is a directory.")
            }
            do {
                _ = try files.replaceItemAt(destination, withItemAt: artifact)
            } catch {
                throw StreamCopyExportError.destinationPublishFailed(error.localizedDescription)
            }
        } else {
            try moveNewFile(artifact, to: destination)
        }
    }

    static func publishNewFiles(_ outputs: [(artifact: URL, destination: URL)], protecting sources: [URL]) throws {
        try requireAvailable(outputs.map(\.destination), protecting: sources)
        var installed: [(URL, Identity)] = []
        do {
            for (artifact, destination) in outputs {
                try Task.checkCancellation()
                guard let identity = Identity(url: artifact) else {
                    throw StreamCopyExportError.destinationPublishFailed("Temporary output is missing.")
                }
                try moveNewFile(artifact, to: destination)
                installed.append((destination, identity))
            }
        } catch {
            for (url, identity) in installed.reversed() where Identity(url: url, followSymlinks: false) == identity {
                try? FileManager.default.removeItem(at: url)
            }
            throw error
        }
    }

    private static func protectSources(_ sources: [URL], from destination: URL) throws {
        if sources.contains(where: { sameFile($0, destination) }) {
            throw StreamCopyExportError.invalidPlan(ExportBlockingIssue.outputMatchesSource.message)
        }
    }

    private static func moveNewFile(_ artifact: URL, to destination: URL) throws {
        let result = artifact.withUnsafeFileSystemRepresentation { source in
            destination.withUnsafeFileSystemRepresentation { target in
                guard let source, let target else { return EINVAL }
                return renamex_np(source, target, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
            }
        }
        guard result != 0 else { return }
        if result == EEXIST {
            throw StreamCopyExportError.destinationExists(destination)
        }
        // Some volumes do not implement exclusive rename. FileManager's move also requires a vacant destination.
        if result == ENOTSUP || result == EXDEV {
            do {
                try FileManager.default.moveItem(at: artifact, to: destination)
                return
            } catch {
                let underlying = error as NSError
                if underlying.domain == NSCocoaErrorDomain, underlying.code == NSFileWriteFileExistsError {
                    throw StreamCopyExportError.destinationExists(destination)
                }
                throw StreamCopyExportError.destinationPublishFailed(error.localizedDescription)
            }
        }
        let detail = NSError(domain: NSPOSIXErrorDomain, code: Int(result)).localizedDescription
        throw StreamCopyExportError.destinationPublishFailed(detail)
    }
}

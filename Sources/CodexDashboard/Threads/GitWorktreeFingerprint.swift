import CryptoKit
import Darwin
import Foundation

/// Hash file contents rather than Git's clean/dirty summary. A commit or staging
/// operation alone does not change this identity. Ignored build output is excluded.
actor GitWorktreeFingerprint {
    private struct FileIdentity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let mode: mode_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            mode = info.st_mode
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    private struct FileDigest: Sendable {
        let identity: FileIdentity
        let digest: Data
    }

    private struct Snapshot: Sendable {
        let fingerprint: String
        let files: [String: FileDigest]
    }

    private enum ScanError: Error { case unreadableFile }

    private var filesByWorktree: [String: [String: FileDigest]] = [:]

    func retainCache(for paths: Set<String>) {
        filesByWorktree = filesByWorktree.filter { paths.contains($0.key) }
    }

    func load(at path: String) async -> String? {
        let snapshot = await Self.scan(at: path, previousFiles: filesByWorktree[path] ?? [:])
        filesByWorktree[path] = snapshot?.files
        return snapshot?.fingerprint
    }

    private static func scan(at path: String, previousFiles: [String: FileDigest]) async -> Snapshot? {
        do {
            async let listedFiles = Subprocess.run(
                executableURL: GitExecutable.url,
                arguments: ["--no-optional-locks", "-C", path, "ls-files", "-z", "--cached", "--others", "--exclude-standard",
                            "--", ".", ":(exclude).DS_Store", ":(exclude)**/.DS_Store"],
                timeout: 3
            )
            async let stagedFiles = Subprocess.run(executableURL: GitExecutable.url,
                arguments: ["--no-optional-locks", "-C", path, "ls-files", "--stage", "-z", "--", "."], timeout: 3)
            let (files, staged) = try await (listedFiles, stagedFiles)
            guard files.terminationStatus == 0, staged.terminationStatus == 0 else { return nil }
            let names = Set(files.standardOutput.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }).sorted()
            var submodules: [String: String] = [:]
            var submoduleFiles: [String: FileDigest] = [:]
            for record in staged.standardOutput.split(separator: 0) {
                guard let tab = record.firstIndex(of: 9) else { return nil }
                let metadata = String(decoding: record[..<tab], as: UTF8.self).split(separator: " ")
                guard metadata.count == 3 else { return nil }
                guard metadata[0] == "160000" else { continue }
                guard metadata[2] == "0" else { return nil } // Unresolved gitlinks cannot establish a checkpoint.
                let name = String(decoding: record[record.index(after: tab)...], as: UTF8.self)
                let directory = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent(name)
                guard let snapshot = try await submoduleSnapshot(
                    at: directory, indexRevision: String(metadata[1]), previousFiles: previousFiles
                ) else { return nil }
                submodules[name] = snapshot.fingerprint
                submoduleFiles.merge(snapshot.files, uniquingKeysWith: { _, latest in latest })
            }
            let fileScan = Task.detached(priority: .utility) { () throws -> Snapshot? in
                let root = URL(fileURLWithPath: path, isDirectory: true)
                var files = submoduleFiles
                var hash = SHA256()
                func append(_ value: String) {
                    let bytes = Data(value.utf8)
                    hash.update(data: Data("\(bytes.count):".utf8))
                    hash.update(data: bytes)
                }
                for name in names {
                    try Task.checkCancellation()
                    if let identity = submodules[name] {
                        append(name)
                        append("submodule")
                        append(identity)
                        continue
                    }
                    let file = root.appendingPathComponent(name)
                    let filePath = file.path
                    var info = stat()
                    if lstat(filePath, &info) != 0 {
                        if errno == ENOENT { continue }
                        return nil
                    }
                    append(name)
                    append(String(info.st_mode))
                    switch info.st_mode & mode_t(S_IFMT) {
                    case mode_t(S_IFLNK):
                        append(try FileManager.default.destinationOfSymbolicLink(atPath: filePath))
                    case mode_t(S_IFREG):
                        let identity = FileIdentity(info)
                        let entry: FileDigest
                        if let cached = previousFiles[filePath], cached.identity == identity {
                            entry = cached
                        } else {
                            entry = FileDigest(identity: identity, digest: try digest(at: filePath, matching: identity))
                        }
                        files[filePath] = entry
                        hash.update(data: entry.digest)
                    default: return nil
                    }
                }
                return Snapshot(fingerprint: hash.finalize().map { String(format: "%02x", $0) }.joined(), files: files)
            }
            return try await withTaskCancellationHandler {
                try await fileScan.value
            } onCancel: {
                fileScan.cancel()
            }
        } catch { return nil }
    }

    private static func digest(at path: String, matching identity: FileIdentity) throws -> Data {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw ScanError.unreadableFile }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, FileIdentity(info) == identity else {
            throw ScanError.unreadableFile
        }
        var contents = SHA256()
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            contents.update(data: data)
        }
        guard lstat(path, &info) == 0, FileIdentity(info) == identity else {
            throw ScanError.unreadableFile
        }
        return Data(contents.finalize())
    }

    private static func submoduleSnapshot(
        at directory: URL, indexRevision: String, previousFiles: [String: FileDigest]
    ) async throws -> Snapshot? {
        let manager = FileManager.default
        let unpopulated = Snapshot(fingerprint: "unpopulated:" + indexRevision, files: [:])
        let attributes: [FileAttributeKey: Any]
        do { attributes = try manager.attributesOfItem(atPath: directory.path) }
        catch CocoaError.fileReadNoSuchFile {
            // A deinitialized submodule may have no working directory.
            return unpopulated
        }
        guard attributes[.type] as? FileAttributeType == .typeDirectory else { return nil }
        if !manager.fileExists(atPath: directory.appendingPathComponent(".git").path) {
            guard try manager.contentsOfDirectory(atPath: directory.path).isEmpty else { return nil }
            return unpopulated
        }
        let root = try await Subprocess.run(executableURL: GitExecutable.url,
            arguments: ["--no-optional-locks", "-C", directory.path, "rev-parse", "--show-toplevel"], timeout: 3)
        var rootBytes = root.standardOutput
        if rootBytes.last == 10 { rootBytes.removeLast() }
        guard root.terminationStatus == 0,
              FileSystemPath.canonicalPath(String(decoding: rootBytes, as: UTF8.self)) == FileSystemPath.canonicalPath(directory.path)
        else { return nil }
        let head = try await Subprocess.run(executableURL: GitExecutable.url,
            arguments: ["--no-optional-locks", "-C", directory.path, "rev-parse", "--verify", "HEAD"], timeout: 3)
        guard head.terminationStatus == 0,
              let contents = await scan(at: directory.path, previousFiles: previousFiles)
        else { return nil }
        return Snapshot(
            fingerprint: "populated:" + String(decoding: head.standardOutput, as: UTF8.self) + contents.fingerprint,
            files: contents.files
        )
    }
}

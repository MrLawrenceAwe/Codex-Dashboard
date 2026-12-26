import Darwin
import Foundation
import os

/// Finds tool activity in checkouts outside the chat’s working directory.
struct RolloutGitActivityReader {
    private struct Entry {
        var signature: FileSignature?
        var offset: UInt64 = 0
        var skippingLine = false
        var start: ThreadLifecycleEvent?
        var turnDirectories: Set<String> = []
        var terminalEvents: [String: ThreadLifecycleEvent] = [:]

        mutating func consume(_ line: Data) {
            if let event = RolloutActivityReader.inspect(line) {
                if event.kind == .started {
                    start = event
                } else {
                    for directory in turnDirectories { terminalEvents[directory] = event }
                    start = nil
                }
                turnDirectories.removeAll()
                return
            }
            guard start != nil else { return }
            turnDirectories.formUnion(Self.directories(in: line))
        }

        private static func directories(in line: Data) -> Set<String> {
            guard line.range(of: Data("workdir".utf8)) != nil
                    || line.range(of: Data("*** Begin Patch".utf8)) != nil,
                  let envelope = try? JSONDecoder().decode(ToolCall.self, from: line),
                  envelope.type == "response_item" else { return [] }
            switch (envelope.payload.type, envelope.payload.name) {
            case ("function_call", "exec_command"):
                guard let arguments = envelope.payload.arguments,
                      let directory = try? JSONDecoder().decode(ShellArguments.self, from: Data(arguments.utf8)).workdir,
                      directory.hasPrefix("/") else { return [] }
                return [directory]
            case ("custom_tool_call", "apply_patch"):
                return patchDirectories(envelope.payload.input ?? "")
            case ("custom_tool_call", "exec"):
                let input = envelope.payload.input ?? ""
                var directories = Set<String>()
                if input.contains("tools.exec_command(") {
                    let workdir = #/(?:"workdir"|'workdir'|\bworkdir)\s*:\s*(?:"(/[^"\r\n]+)"|'(/[^'\r\n]+)')/#
                    directories.formUnion(input.matches(of: workdir).compactMap { $0.output.1 ?? $0.output.2 }.map(String.init))
                }
                if input.contains("tools.apply_patch(") {
                    directories.formUnion(patchDirectories(input.replacingOccurrences(of: #"\n"#, with: "\n")))
                }
                return directories
            default:
                return []
            }
        }

        private static func patchDirectories(_ input: String) -> Set<String> {
            let header = #/^\*\*\* (?:(?:Add|Update|Delete) File|Move to): (/.+)$/#
            return Set(input.split(separator: "\n").compactMap { line in
                guard let path = line.wholeMatch(of: header)?.output.1 else { return nil }
                var directory = URL(fileURLWithPath: String(path)).deletingLastPathComponent()
                var isDirectory: ObjCBool = false
                while directory.path != "/" {
                    if FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
                       isDirectory.boolValue {
                        return directory.path
                    }
                    directory.deleteLastPathComponent()
                }
                return nil
            })
        }
    }

    private struct ToolCall: Decodable {
        struct Payload: Decodable {
            let type: String
            let name: String
            let input: String?
            let arguments: String?
        }
        let type: String
        let payload: Payload
    }

    private struct ShellArguments: Decodable {
        let workdir: String?
    }

    private var entries: [String: Entry] = [:]

    mutating func retainCache(for paths: Set<String>) {
        entries = entries.filter { paths.contains($0.key) }
    }

    // Keep the first Git checkpoint consistent with the first catalog. Scan independent
    // histories concurrently, but leave the usual incremental refresh on the calling actor.
    mutating func preload(_ paths: [String]) {
        let missing = paths.filter { entries[$0] == nil }
        let workers = 4
        guard missing.count >= workers else { return }
        let results = OSAllocatedUnfairLock(initialState: [String: Entry]())
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            var reader = RolloutGitActivityReader()
            for index in stride(from: worker, to: missing.count, by: workers) {
                _ = reader.activity(at: missing[index], startedSince: nil)
            }
            results.withLock { [batch = reader.entries] in $0.merge(batch) { _, updated in updated } }
        }
        entries.merge(results.withLock { $0 }) { _, updated in updated }
    }

    mutating func activity(at path: String, startedSince: Date?) -> [String: ThreadLifecycleEvent] {
        let url = URL(fileURLWithPath: path)
        guard let signature = try? FileSignature.read(at: url) else { return [:] }
        var entry = entries[path] ?? Entry()
        if entry.signature != signature {
            if let previous = entry.signature, previous.size >= signature.size { entry = Entry() }
            guard let handle = try? FileHandle(forReadingFrom: url) else { return [:] }
            defer { try? handle.close() }
            // Limit historical discovery, but consume every append in order so a
            // large tool response cannot detach a completion from its checkout.
            let limit: UInt64 = 1024 * 1024
            if entry.signature == nil, signature.size > limit {
                entry.offset = signature.size - limit
                entry.skippingLine = true
            }
            guard (try? handle.seek(toOffset: entry.offset)) != nil else { return [:] }
            var cursor = entry.offset
            var line = Data()
            while cursor < signature.size {
                let count = Int(min(limit, signature.size - cursor))
                guard let bytes = try? handle.read(upToCount: count), !bytes.isEmpty else { return [:] }
                var start = bytes.startIndex
                while start < bytes.endIndex {
                    let end = bytes.withUnsafeBytes { buffer -> Int in
                        let offset = start - bytes.startIndex
                        guard let base = buffer.baseAddress,
                              let newline = memchr(base + offset, 10, buffer.count - offset) else { return bytes.endIndex }
                        return bytes.startIndex + base.distance(to: newline)
                    }
                    if !entry.skippingLine {
                        if line.count + (end - start) <= limit {
                            line.append(bytes[start..<end])
                        } else {
                            entry.skippingLine = true
                        }
                    }
                    guard end < bytes.endIndex else { break }
                    if !entry.skippingLine { entry.consume(line) }
                    entry.skippingLine = false
                    line.removeAll(keepingCapacity: true)
                    start = end + 1
                    entry.offset = cursor + UInt64(start)
                }
                cursor += UInt64(bytes.count)
            }
            // Reread a short unfinished line when the next append arrives.
            if entry.skippingLine { entry.offset = cursor }
            entry.signature = signature
            entries[path] = entry
        }
        var activity = entry.terminalEvents
        if let start = entry.start, let startedSince, start.timestamp >= startedSince {
            for directory in entry.turnDirectories { activity[directory] = start }
        }
        return activity
    }
}

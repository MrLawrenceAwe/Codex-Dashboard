import Foundation

/// Finds worktree activity in chats whose working directory is outside a repository.
struct RolloutGitActivityReader {
    private struct Entry {
        var signature: FileSignature?
        var offset: UInt64 = 0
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

    mutating func activity(at path: String, startedSince: Date?) -> [String: ThreadLifecycleEvent] {
        let url = URL(fileURLWithPath: path)
        guard let signature = try? FileSignature.read(at: url) else { return [:] }
        var entry = entries[path] ?? Entry()
        if entry.signature != signature {
            if let previous = entry.signature, previous.size >= signature.size { entry = Entry() }
            guard let handle = try? FileHandle(forReadingFrom: url) else { return [:] }
            defer { try? handle.close() }
            // Bound the initial read of old chats. Later polls scan appended lines.
            let limit: UInt64 = 1024 * 1024
            let lowerBound = signature.size > limit ? signature.size - limit : 0
            let offset = max(lowerBound, entry.offset)
            guard (try? handle.seek(toOffset: offset)) != nil else { return [:] }
            let bytes = (try? handle.read(upToCount: Int(signature.size - offset))) ?? Data()
            if offset > entry.offset {
                entry.start = nil
                entry.turnDirectories.removeAll()
            }
            if let end = bytes.lastIndex(of: 10) {
                let lines = bytes[..<end].split(separator: 10, omittingEmptySubsequences: false)
                for line in lines.dropFirst(offset > entry.offset ? 1 : 0) { entry.consume(line) }
                entry.offset = offset + UInt64(end) + 1
            }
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

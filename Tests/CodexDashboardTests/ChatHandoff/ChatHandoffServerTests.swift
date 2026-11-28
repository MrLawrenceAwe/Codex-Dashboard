import XCTest
import Foundation
@testable import CodexDashboard

@MainActor
final class ChatHandoffServerTests: XCTestCase {
    @MainActor
    private final class Client {
        let socket: URLSessionWebSocketTask
        var nextID = 0
        let binary: Bool
        let automaticallyApproves: Bool
        var notifications: [String] = []
        var approvals = 0
        init(_ endpoint: ChatHandoffServer.Endpoint, binary: Bool = false, automaticallyApproves: Bool = true) {
            self.binary = binary
            self.automaticallyApproves = automaticallyApproves
            var components = URLComponents(string: endpoint.url)!
            let secret = components.password!
            components.user = nil; components.password = nil
            var request = URLRequest(url: components.url!)
            request.setValue("Basic " + Data("dashboard:\(secret)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
            socket = URLSession.shared.webSocketTask(with: request)
            socket.resume()
        }
        func call(_ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
            nextID += 1
            let id = nextID
            let data = try JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params])
            try await socket.send(binary ? .data(data) : .string(String(decoding: data, as: UTF8.self)))
            while true {
                let message = try await socket.receive()
                let raw: Data
                switch message { case .string(let text): raw = Data(text.utf8); case .data(let data): raw = data; @unknown default: continue }
                let object = try JSONSerialization.jsonObject(with: raw) as! [String: Any]
                if let method = object["method"] as? String {
                    notifications.append(method)
                    if method == "item/commandExecution/requestApproval", let approvalID = object["id"] as? String {
                        approvals += 1
                        if automaticallyApproves {
                            let response = try JSONSerialization.data(withJSONObject: ["id": approvalID, "result": ["decision": "accept"]])
                            try await socket.send(.data(response))
                        }
                    }
                }
                if (object["id"] as? Int) == id { return object }
            }
        }

        func interrupt(threadID: String = "same", startResponse: [String: Any]) async throws {
            let result = try XCTUnwrap(startResponse["result"] as? [String: Any])
            let turn = try XCTUnwrap(result["turn"] as? [String: Any])
            let turnID = try XCTUnwrap(turn["id"] as? String)
            let response = try await call("turn/interrupt", ["threadId": threadID, "turnId": turnID])
            XCTAssertNil(response["error"])
        }
    }

    private func makeServer(readTimeout: Duration = .seconds(60)) throws -> ChatHandoffServer {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("handoff-test-\(UUID())")
        let history = root.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
        let fake = root.appendingPathComponent("codex")
        try Self.fakeServer.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
        var windows: [ChatHandoffServer.Window] = []
        for name in ["A", "B"] {
            let home = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            let claims = Data("{\"email\":\"\(name)@example.test\",\"https://api.openai.com/auth\":{\"chatgpt_plan_type\":\"plus\"}}".utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
            let credential: [String: Any] = ["tokens": ["account_id": name, "id_token": "e30.\(claims).test", "access_token": "test"]]
            try JSONSerialization.data(withJSONObject: credential).write(to: home.appendingPathComponent("auth.json"))
            windows.append(.init(id: name == "A" ? "main" : name, home: home, accountIdentifier: name, token: UUID().uuidString))
        }
        return ChatHandoffServer(configuration: .init(root: root.appendingPathComponent("broker"), historyHome: history, executable: fake, windows: windows),
                                 readTimeout: readTimeout)
    }

    func testRoutesAccountsWithoutOverlappingWritersOrReplayingRejectedTurns() async throws {
        let server = try makeServer()
        let history = server.configuration.historyHome
        let root = history.deletingLastPathComponent()
        let windows = server.configuration.windows
        defer { Task { try? await server.shutdown(); try? FileManager.default.removeItem(at: root) } }
        let endpoints = try await server.start()
        let a = Client(endpoints[0]), b = Client(endpoints[1], binary: true)
        defer { a.socket.cancel(); b.socket.cancel() }
        _ = try await a.call("initialize")
        _ = try await b.call("initialize")
        let empty = try await a.call("thread/start")
        XCTAssertNil(empty["error"])
        let emptyThread = try XCTUnwrap((empty["result"] as? [String: Any])?["thread"] as? [String: Any])
        let emptyID = try XCTUnwrap(emptyThread["id"] as? String)
        let ephemeral = try await a.call("thread/start", ["ephemeral": true])
        XCTAssertNil(ephemeral["error"])
        let first = try await a.call("turn/start", ["threadId": "same"])
        XCTAssertNil(first["error"])
        let accountA = (first["result"] as? [String: Any])?["account"] as? String
        XCTAssertEqual(accountA, "A")
        let overlap = try await b.call("turn/start", ["threadId": "same"])
        XCTAssertNotNil(overlap["error"])
        let steer = try await b.call("turn/steer", ["threadId": "same"])
        XCTAssertNotNil(steer["error"])
        let read = try await b.call("thread/read", ["threadId": "same"])
        XCTAssertNil(read["error"])
        let settings = try await b.call("configRequirements/read")
        XCTAssertNil(settings["error"])
        let write = try await b.call("config/batchWrite")
        XCTAssertNotNil(write["error"])
        try await a.interrupt(startResponse: first)
        let second = try await b.call("turn/start", ["threadId": "same"])
        XCTAssertEqual((second["result"] as? [String: Any])?["account"] as? String, "B")
        try await b.interrupt(startResponse: second)
        let aFile = windows[0].home.appendingPathComponent("auth.json")
        let originalA = try Data(contentsOf: aFile)
        try Data(contentsOf: windows[1].home.appendingPathComponent("auth.json")).write(to: aFile)
        let invalid = try await a.call("turn/start", ["threadId": "same"])
        XCTAssertNotNil(invalid["error"], "A mismatched credential must not start a turn")
        try originalA.write(to: aFile)
        let third = try await a.call("turn/start", ["threadId": "same"])
        XCTAssertEqual((third["result"] as? [String: Any])?["account"] as? String, "A")
        try await a.interrupt(startResponse: third)
        XCTAssertFalse(a.notifications.contains("account/updated"))
        XCTAssertFalse(b.notifications.contains("account/updated"))

        // Reopen the main window on the same endpoint using saved account B.
        // Old connections stay bound to A and cannot act with B's credentials.
        let bCredential = try Data(contentsOf: windows[1].home.appendingPathComponent("auth.json"))
        try bCredential.write(to: aFile, options: .atomic)
        let stale = try await a.call("turn/start", ["threadId": "same"])
        XCTAssertNotNil(stale["error"])
        let switched = Client(endpoints[0])
        defer { switched.socket.cancel() }
        let initialized = try await switched.call("initialize")
        XCTAssertNil(initialized["error"])
        let switchedTurn = try await switched.call("turn/start", ["threadId": "same"])
        XCTAssertEqual((switchedTurn["result"] as? [String: Any])?["account"] as? String, "B")
        try await switched.interrupt(startResponse: switchedTurn)
        let separateTurn = try await b.call("turn/start", ["threadId": "same"])
        XCTAssertEqual((separateTurn["result"] as? [String: Any])?["account"] as? String, "B")
        try await b.interrupt(startResponse: separateTurn)
        // A second broker cannot acquire the same history while its owner lives.
        let duplicate = ChatHandoffServer(configuration: server.configuration)
        do { _ = try await duplicate.start(); XCTFail("Two owners were admitted") } catch {}
        try await server.shutdown()
        let events = try String(contentsOf: history.appendingPathComponent("writers"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(events, ["A", "B", "A", "B", "B"], "Only admitted turns reached the writer")
        XCTAssertEqual(a.approvals, 2)
        XCTAssertEqual(b.approvals, 2)
        XCTAssertEqual(switched.approvals, 1)
        let approvals = try String(contentsOf: history.appendingPathComponent("approvals"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(approvals, ["A", "B", "A", "B", "B"], "Approvals are routed back with the original server IDs")
        let resumes = try String(contentsOf: history.appendingPathComponent("resumes"), encoding: .utf8).split(separator: "\n")
        XCTAssertTrue(resumes.contains(Substring(emptyID)), "An empty chat is resumed after its rollout is saved")
        XCTAssertFalse(resumes.contains("ephemeral"), "An ephemeral chat is never restored on another writer")
    }

    func testFirstTurnSurvivesSwitchBeforeAnyMessages() async throws {
        let server = try makeServer()
        let history = server.configuration.historyHome
        defer { Task { try? await server.shutdown(); try? FileManager.default.removeItem(at: history.deletingLastPathComponent()) } }
        let endpoints = try await server.start()
        let a = Client(endpoints[0]), b = Client(endpoints[1])
        defer { a.socket.cancel(); b.socket.cancel() }
        _ = try await a.call("initialize")
        _ = try await b.call("initialize")
        let draft = try await a.call("thread/start")
        let thread = try XCTUnwrap((draft["result"] as? [String: Any])?["thread"] as? [String: Any])
        let threadID = try XCTUnwrap(thread["id"] as? String)
        let rollout = try XCTUnwrap(thread["path"] as? String)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rollout))
        let otherDraft = try await b.call("thread/start")
        XCTAssertNil(otherDraft["error"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: rollout))
        XCTAssertFalse(FileManager.default.fileExists(atPath: history.appendingPathComponent("writers").path))
        let firstTurn = try await a.call("turn/start", ["threadId": threadID])
        XCTAssertEqual((firstTurn["result"] as? [String: Any])?["account"] as? String, "A")
        try await a.interrupt(threadID: threadID, startResponse: firstTurn)
        try await server.shutdown()
    }

    func testReadTimeoutLeavesBothClientsConnectedAndTurnInterruptible() async throws {
        let server = try makeServer(readTimeout: .milliseconds(250))
        let history = server.configuration.historyHome
        defer { Task { try? await server.shutdown(); try? FileManager.default.removeItem(at: history.deletingLastPathComponent()) } }
        let endpoints = try await server.start()
        try JSONEncoder().encode(endpoints).write(to: server.readyFile)
        let a = Client(endpoints[0]), b = Client(endpoints[1])
        defer { a.socket.cancel(); b.socket.cancel() }
        _ = try await a.call("initialize")
        _ = try await b.call("initialize")
        let turn = try await a.call("turn/start", ["threadId": "same"])
        XCTAssertNil(turn["error"])
        let stalled = try await b.call("thread/list", ["stall": true])
        XCTAssertEqual((stalled["error"] as? [String: Any])?["message"] as? String,
                       ChatHandoffError.readTimedOut.localizedDescription)
        XCTAssertTrue(FileManager.default.fileExists(atPath: server.readyFile.path))
        let nextRead = try await b.call("thread/list")
        XCTAssertNil(nextRead["error"])
        try await a.interrupt(startResponse: turn)
        XCTAssertTrue(a.notifications.contains("turn/completed"))
        try await server.shutdown()
    }

    func testApprovalSurvivesReconnectOnTheSameWindowAndAccount() async throws {
        let server = try makeServer()
        let history = server.configuration.historyHome
        defer { Task { try? await server.shutdown(); try? FileManager.default.removeItem(at: history.deletingLastPathComponent()) } }
        let endpoints = try await server.start()
        let original = Client(endpoints[0], automaticallyApproves: false)
        let other = Client(endpoints[1])
        defer { original.socket.cancel(); other.socket.cancel() }
        _ = try await original.call("initialize")
        let turn = try await original.call("turn/start", ["threadId": "same"])
        XCTAssertEqual(original.approvals, 1)
        original.socket.cancel(with: .goingAway, reason: nil)

        let mainAuth = server.configuration.windows[0].home.appendingPathComponent("auth.json")
        let originalCredential = try Data(contentsOf: mainAuth)
        let otherAuth = server.configuration.windows[1].home.appendingPathComponent("auth.json")
        try Data(contentsOf: otherAuth).write(to: mainAuth, options: .atomic)
        let wrongAccount = Client(endpoints[0])
        defer { wrongAccount.socket.cancel() }
        _ = try await wrongAccount.call("initialize")
        _ = try await wrongAccount.call("thread/read")
        _ = try await other.call("initialize")
        _ = try await other.call("thread/read")
        XCTAssertEqual(wrongAccount.approvals, 0)
        XCTAssertEqual(other.approvals, 0)

        try originalCredential.write(to: mainAuth, options: .atomic)
        let reconnected = Client(endpoints[0])
        defer { reconnected.socket.cancel() }
        _ = try await reconnected.call("initialize")
        let deadline = ContinuousClock.now + .seconds(2)
        while reconnected.approvals == 0, ContinuousClock.now < deadline {
            _ = try await reconnected.call("thread/read")
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(reconnected.approvals, 1)
        try await reconnected.interrupt(startResponse: turn)
        try await server.shutdown()
        XCTAssertEqual(try String(contentsOf: history.appendingPathComponent("approvals"), encoding: .utf8), "A\n")
    }

    func testWriterExitInvalidatesPublishedEndpointAndAllowsReplacement() async throws {
        let server = try makeServer()
        let root = server.configuration.historyHome.deletingLastPathComponent()
        defer { Task { try? await server.shutdown(); try? FileManager.default.removeItem(at: root) } }
        let endpoints = try await server.start()
        try JSONEncoder().encode(endpoints).write(to: server.readyFile)
        let original = Client(endpoints[0])
        defer { original.socket.cancel() }
        _ = try await original.call("initialize")
        let failure = try await original.call("test/exitWriter")
        XCTAssertNotNil(failure["error"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: server.readyFile.path))
        try await server.shutdown()

        let replacement = ChatHandoffServer(configuration: server.configuration)
        defer { Task { try? await replacement.shutdown() } }
        let recovered = Client(try await replacement.start()[0])
        defer { recovered.socket.cancel() }
        let initialized = try await recovered.call("initialize")
        XCTAssertNil(initialized["error"])
        try await replacement.shutdown()
    }

    func testNormalChatGPTHistoryIsRejectedBeforeOpeningAWriter() async throws {
        let server = try makeServer()
        let configuration = server.configuration
        let root = configuration.historyHome.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let unsafe = ChatHandoffServer(configuration: .init(
            root: configuration.root, historyHome: CodexConfiguration.codexDirectory,
            executable: configuration.executable, windows: configuration.windows
        ))
        do {
            _ = try await unsafe.start()
            XCTFail("A broker must never adopt normal ChatGPT history")
        } catch {
            guard case ChatHandoffError.nativeHistory = error else { return XCTFail("Unexpected error") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: configuration.root.path))
    }

    func testFailedBackendInitializationNeverPublishesReadinessAndReleasesOwnership() async throws {
        let server = try makeServer()
        let configuration = server.configuration
        let root = configuration.historyHome.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let failing = "#!/bin/sh\nprintf '%s\\n' 'configuration error secret-do-not-log' >&2\nexit 3\n"
        try failing.write(to: configuration.executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: configuration.executable.path)
        do {
            _ = try await server.start()
            XCTFail("An uninitialized backend must not publish endpoints")
        } catch { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: server.readyFile.path))
        try Self.fakeServer.write(to: configuration.executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: configuration.executable.path)
        let replacement = ChatHandoffServer(configuration: configuration)
        _ = try await replacement.start()
        try await replacement.shutdown()
        let diagnostics = try String(contentsOf: configuration.root.appendingPathComponent("diagnostics.log"), encoding: .utf8)
        XCTAssertTrue(diagnostics.contains("startup.failed"))
        XCTAssertFalse(diagnostics.contains("secret-do-not-log"))
        XCTAssertFalse(diagnostics.contains(configuration.windows[0].token))
    }

    func testIsolatedHistoryCannotRedirectSessionsIntoNormalHistory() async throws {
        let server = try makeServer()
        let configuration = server.configuration
        let root = configuration.historyHome.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(
            at: configuration.historyHome.appendingPathComponent("sessions"),
            withDestinationURL: CodexConfiguration.codexDirectory.appendingPathComponent("sessions")
        )
        do {
            _ = try await server.start()
            XCTFail("A symlink must not bypass native history isolation")
        } catch {
            guard case ChatHandoffError.nativeHistory = error else { return XCTFail("Unexpected error") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: configuration.root.path))
    }

    func testCopiedDatabaseCannotResumeOriginalRolloutPaths() async throws {
        let server = try makeServer()
        let configuration = server.configuration
        let root = configuration.historyHome.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let database = configuration.historyHome.appendingPathComponent("state_5.sqlite")
        let result = try await Subprocess.run(executableURL: URL(fileURLWithPath: "/usr/bin/sqlite3"),
            arguments: [database.path, "CREATE TABLE threads (rollout_path TEXT); INSERT INTO threads VALUES ('/tmp/other-owner/session.jsonl');"], timeout: 5)
        XCTAssertEqual(result.terminationStatus, 0)
        do {
            _ = try await server.start()
            XCTFail("A copied history must not open another owner's rollout")
        } catch {
            guard case ChatHandoffError.nativeHistory = error else { return XCTFail("Unexpected error") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: configuration.root.path))
    }

    func testSlowRequestDoesNotBlockLaterRequestsOrWebSocketPings() async throws {
        let server = try makeServer(readTimeout: .seconds(2))
        let root = server.configuration.historyHome.deletingLastPathComponent()
        defer { Task { try? await server.shutdown(); try? FileManager.default.removeItem(at: root) } }
        let client = Client(try await server.start()[0])
        defer { client.socket.cancel() }
        _ = try await client.call("initialize")
        let first = Task { try await client.call("thread/list", ["stall": true])["error"] == nil }
        try await Task.sleep(for: .milliseconds(30))
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            client.socket.sendPing { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
        let second = try await client.call("thread/list")
        let initial = try await first.value
        XCTAssertTrue(initial)
        XCTAssertNil(second["error"])
    }

    func testManagedHealthAndExplicitInterruptionAreAvailableDuringATurn() async throws {
        let server = try makeServer()
        let root = server.configuration.historyHome.deletingLastPathComponent()
        defer { Task { try? await server.shutdown(); try? FileManager.default.removeItem(at: root) } }
        let client = Client(try await server.start()[0])
        defer { client.socket.cancel() }
        _ = try await client.call("initialize")
        _ = try await client.call("turn/start", ["threadId": "same"])
        let busy = try await client.call("dashboard/status")["result"] as? [String: Any]
        XCTAssertEqual(busy?["healthy"] as? Bool, true)
        XCTAssertEqual(busy?["safeToStop"] as? Bool, false)
        let interrupted = try await client.call("dashboard/interrupt")
        XCTAssertNil(interrupted["error"])
        XCTAssertEqual((interrupted["result"] as? [String: Any])?["stopped"] as? Bool, true)
        let idle = try await client.call("dashboard/status")["result"] as? [String: Any]
        XCTAssertEqual(idle?["safeToStop"] as? Bool, true)
    }

    func testRegistersNewAccountWithoutInterruptingActiveTurn() async throws {
        let server = try makeServer()
        let history = server.configuration.historyHome
        let workspace = ManagedChatWorkspace(root: history.deletingLastPathComponent())
        defer { Task { try? await server.shutdown(); try? FileManager.default.removeItem(at: workspace.root) } }
        let endpoints = try await server.start()
        let first = Client(endpoints[0])
        defer { first.socket.cancel() }
        _ = try await first.call("initialize")
        let started = try await first.call("turn/start", ["threadId": "same"])
        XCTAssertNil(started["error"])

        let accountID = UUID()
        try workspace.profile(accountID).prepare(
            credential: testAccountCredential(accountID: "C", name: "Third"), expectedAccountID: "C")
        let params = ["accountId": accountID.uuidString, "accountIdentifier": "C"]
        let rpc = ManagedChatRPC(endpoint: endpoints[0])
        _ = try await rpc.request("dashboard/register-window", params: params)
        let newID = accountID.uuidString.lowercased()
        let registered = try JSONDecoder().decode([ChatHandoffServer.Endpoint].self, from: Data(contentsOf: server.readyFile))
        let endpoint = try XCTUnwrap(registered.first { $0.id == newID })
        XCTAssertEqual(registered.dropLast().map(\.url), endpoints.map(\.url))
        _ = try await rpc.request("dashboard/register-window", params: params)
        let retried = try JSONDecoder().decode([ChatHandoffServer.Endpoint].self, from: Data(contentsOf: server.readyFile))
        XCTAssertEqual(retried.map(\.url), registered.map(\.url))

        let newClient = Client(endpoint)
        defer { newClient.socket.cancel() }
        let initialized = try await newClient.call("initialize")
        XCTAssertNil(initialized["error"])
        let overlap = try await newClient.call("turn/start", ["threadId": "same"])
        XCTAssertNotNil(overlap["error"])
        try await first.interrupt(startResponse: started)
        let next = try await newClient.call("turn/start", ["threadId": "same"])
        XCTAssertEqual((next["result"] as? [String: Any])?["account"] as? String, "C")
        try await newClient.interrupt(startResponse: next)
        try await server.shutdown()
    }

    private static let fakeServer = #"""
#!/usr/bin/env python3
import os,json,sys,pathlib,uuid
home=pathlib.Path(os.environ['CODEX_HOME'])
account=json.loads((home/'auth.json').read_text())['tokens']['account_id']
history=pathlib.Path(os.environ['CODEX_SQLITE_HOME'])
stalled=None
def rollout(thread): return history/(thread+'.jsonl')
def send(obj): print(json.dumps(obj),flush=True)
for line in sys.stdin:
 r=json.loads(line);m=r.get('method');i=r.get('id');result={}
 if m=='test/exitWriter': sys.exit(1)
 if m is None and r.get('result',{}).get('decision')=='accept':
  assert i==1
  with (history/'approvals').open('a') as f:f.write(account+'\n')
  continue
 if m=='initialize':
  send({'method':'account/updated','params':{'accountId':account}})
  result={'userAgent':'fake'}
 elif m=='thread/start':
  ephemeral=r['params'].get('ephemeral',False)
  thread='ephemeral' if ephemeral else str(uuid.uuid4())
  result={'thread':{'id':thread,'ephemeral':ephemeral,'path':None if ephemeral else str(rollout(thread))}}
 elif m=='thread/inject_items':
  assert r['params']['items']==[{'type':'other'}]
  rollout(r['params']['threadId']).touch()
 elif m=='thread/resume':
  thread=r['params']['threadId']
  with (history/'resumes').open('a') as f:f.write(thread+'\n')
  if thread!='same' and not rollout(thread).is_file():
   send({'id':i,'error':{'code':-32600,'message':'no rollout found for thread id '+thread}})
   continue
  result={'thread':{'id':thread,'turns':[]}}
 elif m=='thread/read':result={'thread':{'id':'same','turns':[]}}
 elif m=='thread/list':
  if r['params'].get('stall'):
   stalled=i
   continue
  if stalled is not None:
   send({'id':stalled,'result':{'data':[]}})
   stalled=None
  result={'data':[]}
 elif m=='turn/start':
  with (history/'writers').open('a') as f:f.write(account+'\n')
  active_thread=r['params']['threadId']
  active=str(uuid.uuid4())
  send({'method':'turn/started','params':{'threadId':active_thread,'turn':{'id':active}}})
  send({'id':1,'method':'item/commandExecution/requestApproval','params':{'threadId':active_thread,'turnId':active}})
  result={'turn':{'id':active},'account':account}
 elif m=='turn/interrupt':
  if r['params']!={'threadId':active_thread,'turnId':active}:
   send({'id':i,'error':{'code':-32600,'message':'Expected active threadId and turnId'}})
   continue
  send({'method':'turn/completed','params':{'threadId':active_thread,'turn':{'id':active}}})
 if i is not None:send({'id':i,'result':result})
"""#
}

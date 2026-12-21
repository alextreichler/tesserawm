import Testing
import Foundation
@testable import Tessera

@Suite(.serialized) struct IPCTests {
    @Test func roundTripAndStream() async throws {
        let path = NSTemporaryDirectory() + "tessera-test-\(getpid()).sock"
        setenv("TESSERA_SOCKET", path, 1)
        defer { unsetenv("TESSERA_SOCKET") }
        let server = IPCServer(path: path) { args, input, conn in
            if args.first == "stream" {
                for i in 0..<3 { conn.send(["n": i]) }
                conn.close()
            } else {
                conn.reply(["ok": true, "result": ["echo": args, "input": input ?? ""]])
            }
        }
        try server.start()
        defer { server.stop() }
        #expect(throws: IPCServer.StartError.self) { try IPCServer(path: path) { _, _, _ in }.start() }

        // The handler runs on the main queue; call the blocking client off it.
        let resp = try await Task.detached { try IPCClient.request(["focus", "down"], input: "hi") }.value
        #expect(resp["ok"] as? Bool == true)
        let result = resp["result"] as? [String: Any]
        #expect(result?["echo"] as? [String] == ["focus", "down"])
        #expect(result?["input"] as? String == "hi")

        let lines = try await Task.detached { () -> [String] in
            var out: [String] = []
            try IPCClient.stream(["stream"]) { out.append(String(decoding: $0, as: UTF8.self)) }
            return out
        }.value
        #expect(lines == [#"{"n":0}"#, #"{"n":1}"#, #"{"n":2}"#])
    }

    @Test func notRunning() {
        setenv("TESSERA_SOCKET", NSTemporaryDirectory() + "nope-\(getpid()).sock", 1)
        defer { unsetenv("TESSERA_SOCKET") }
        #expect(throws: IPCClient.Failure.self) { try IPCClient.request(["ping"]) }
    }
}

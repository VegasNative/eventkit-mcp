import XCTest
@testable import EventKitMCPCore

/// Protocol behaviour, with a fake tool provider so no calendar access is needed.
final class ServerTests: XCTestCase {
    struct FakeTools: ToolProvider {
        var definitions: [[String: Any]] { [["name": "echo"]] }
        func call(_ name: String, arguments: [String: Any]) async throws -> String {
            switch name {
            case "echo": return arguments["text"] as? String ?? ""
            case "fail": throw ToolError("nope")
            default: throw ToolLookupError.unknownTool(name)
            }
        }
    }

    let server = MCPServer(tools: FakeTools(), write: { _ in })

    private func reply(_ json: String) async -> [String: Any]? {
        await server.reply(to: Data(json.utf8))
    }

    private func mustReply(_ json: String) async throws -> [String: Any] {
        let r = await reply(json)
        return try XCTUnwrap(r)
    }

    func testInitializeEchoesAKnownProtocolVersion() async throws {
        let r = try await mustReply(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#)
        let result = try XCTUnwrap(r["result"] as? [String: Any])
        XCTAssertEqual(result["protocolVersion"] as? String, "2025-06-18")
    }

    func testInitializeOffersOurNewestForAnUnknownVersion() async throws {
        let r = try await mustReply(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2099-01-01"}}"#)
        let result = try XCTUnwrap(r["result"] as? [String: Any])
        XCTAssertEqual(result["protocolVersion"] as? String, MCPServer.supportedProtocolVersions[0])
    }

    func testNotificationsNeverGetAReply() async {
        // Upstream answered unknown notifications with "Method not found".
        let none1 = await reply(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        let none2 = await reply(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":3}}"#)
        let none3 = await reply(#"{"jsonrpc":"2.0","method":"notifications/something_new"}"#)
        XCTAssertNil(none1)
        XCTAssertNil(none2)
        XCTAssertNil(none3)
    }

    func testPing() async throws {
        let r = try await mustReply(#"{"jsonrpc":"2.0","id":"p","method":"ping"}"#)
        XCTAssertEqual(r["id"] as? String, "p")
        XCTAssertNotNil(r["result"] as? [String: Any])
    }

    func testToolSuccessAndFailureUseIsError() async throws {
        let ok = try await mustReply(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"echo","arguments":{"text":"hi"}}}"#)
        let okResult = try XCTUnwrap(ok["result"] as? [String: Any])
        XCTAssertEqual(okResult["isError"] as? Bool, false)
        XCTAssertEqual((okResult["content"] as? [[String: Any]])?.first?["text"] as? String, "hi")

        let bad = try await mustReply(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"fail"}}"#)
        let badResult = try XCTUnwrap(bad["result"] as? [String: Any])
        XCTAssertEqual(badResult["isError"] as? Bool, true)
        XCTAssertEqual((badResult["content"] as? [[String: Any]])?.first?["text"] as? String, "nope")
    }

    func testUnknownToolIsAProtocolError() async throws {
        let r = try await mustReply(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"zzz"}}"#)
        XCTAssertEqual((r["error"] as? [String: Any])?["code"] as? Int, -32602)
    }

    func testUnknownMethodAndParseError() async throws {
        let r = try await mustReply(#"{"jsonrpc":"2.0","id":99,"method":"bogus/method"}"#)
        XCTAssertEqual((r["error"] as? [String: Any])?["code"] as? Int, -32601)
        let p = try await mustReply("{not json")
        XCTAssertEqual((p["error"] as? [String: Any])?["code"] as? Int, -32700)
    }

    func testNonObjectsAndBatchesAreInvalidRequests() async throws {
        let server = MCPServer(tools: FakeTools())
        for raw in ["[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}]", "42", "\"hi\""] {
            let r = await server.reply(to: Data(raw.utf8))
            XCTAssertEqual((r?["error"] as? [String: Any])?["code"] as? Int, -32600, raw)
        }
        XCTAssertFalse(MCPServer.supportedProtocolVersions.contains("2025-03-26"))
    }

    func testArgumentsMustBeAnObject() async throws {
        let server = MCPServer(tools: FakeTools())
        let raw = #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"x","arguments":[1]}}"#
        let r = await server.reply(to: Data(raw.utf8))
        XCTAssertEqual((r?["error"] as? [String: Any])?["code"] as? Int, -32602)
    }

    func testRealToolListIsWellFormed() throws {
        let defs = CalendarTools.definitionList
        XCTAssertEqual(Set(defs.compactMap { $0["name"] as? String }), [
            "calendar_list_calendars", "calendar_list_events", "calendar_search_events", "calendar_get_event",
            "calendar_create_event", "calendar_update_event", "calendar_delete_event",
        ])
        for d in defs {
            let name = d["name"] as? String ?? "?"
            XCTAssertNotNil(d["description"] as? String, name)
            let schema = try XCTUnwrap(d["inputSchema"] as? [String: Any], name)
            XCTAssertEqual(schema["type"] as? String, "object", name)
            let props = try XCTUnwrap(schema["properties"] as? [String: Any], name)
            for req in schema["required"] as? [String] ?? [] {
                XCTAssertNotNil(props[req], "\(name) requires undeclared \(req)")
            }
            XCTAssertTrue(JSONSerialization.isValidJSONObject(d), name)
        }
    }
}

/// End to end against the built binary. Only protocol traffic: no tool call
/// here touches the calendar, so the tests need no permission.
final class BinaryTests: XCTestCase {
    private var binary: URL {
        Bundle.allBundles.first { $0.bundlePath.hasSuffix(".xctest") }!
            .bundleURL.deletingLastPathComponent().appendingPathComponent("eventkit-mcp")
    }

    func testHandshakeOverStdio() throws {
        let process = Process()
        process.executableURL = binary
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { process.terminate(); process.waitUntilExit() }

        let messages = [
            #"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"0"}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#,
        ]
        input.fileHandleForWriting.write(Data((messages.joined(separator: "\n") + "\n").utf8))

        // Expect exactly three replies (ids 0, 1, 2), newline-delimited, in order.
        var buffer = Data()
        let deadline = Date().addingTimeInterval(10)
        while buffer.filter({ $0 == 0x0A }).count < 3 && Date() < deadline {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { usleep(20_000) } else { buffer.append(chunk) }
        }
        let lines = String(decoding: buffer, as: UTF8.self).split(separator: "\n")
        XCTAssertEqual(lines.count, 3)
        let replies = try lines.map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
        XCTAssertEqual(replies.map { $0["id"] as? Int }, [0, 1, 2])
        XCTAssertFalse(String(decoding: buffer, as: UTF8.self).hasPrefix("Content-Length"))
        let tools = (replies[1]["result"] as? [String: Any])?["tools"] as? [[String: Any]]
        XCTAssertEqual(tools?.count, 7)
    }

    func testInfoPlistIsEmbedded() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/otool")
        p.arguments = ["-s", "__TEXT", "__info_plist", binary.path]
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        p.waitUntilExit()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertTrue(text.contains("Contents of (__TEXT,__info_plist) section"))
        XCTAssertGreaterThan(text.split(separator: "\n").count, 3, "section is empty")
    }
}

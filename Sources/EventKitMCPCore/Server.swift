import Foundation

/// A failure the model should see and can act on (bad input, not found, no
/// access). Returned as a tool result with `isError: true`, per the MCP spec,
/// rather than as a protocol error.
public struct ToolError: Error, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
}

public enum ToolLookupError: Error { case unknownTool(String) }

public protocol ToolProvider {
    /// The `tools/list` entries.
    var definitions: [[String: Any]] { get }
    /// Runs one tool. Throws `ToolError` for user-facing failures and
    /// `ToolLookupError.unknownTool` for a name it does not know.
    func call(_ name: String, arguments: [String: Any]) async throws -> String
}

/// A minimal MCP server over stdio: JSON-RPC 2.0, tools only.
public final class MCPServer {
    public static let name = "eventkit-mcp"
    public static let version = "2.2.1"
    /// Newest first. We answer with the client's version when we know it.
    // 2025-03-26 is left out on purpose: it is the one version that requires
    // JSON-RPC batches, which this server doesn't take.
    public static let supportedProtocolVersions = ["2025-11-25", "2025-06-18", "2024-11-05"]

    private let tools: ToolProvider
    private let write: (Data) -> Void
    private var codec = StdioMessageCodec()

    public init(tools: ToolProvider, write: @escaping (Data) -> Void = MCPServer.writeStdout) {
        self.tools = tools
        self.write = write
    }

    public static func writeStdout(_ data: Data) {
        FileHandle.standardOutput.write(data)
    }

    /// Reads stdin until EOF. Requests are handled one at a time, in order.
    public func run() async {
        setbuf(stdout, nil)
        let fd = FileHandle.standardInput.fileDescriptor
        let size = 64 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { buffer.deallocate() }

        while true {
            let n = Darwin.read(fd, buffer, size)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { break }
            codec.append(Data(bytes: buffer, count: n))
            while let message = codec.nextMessage() {
                if let reply = await reply(to: message) { send(reply) }
            }
        }
    }

    /// The reply to one raw message, or nil when none is due (notifications).
    public func reply(to data: Data) async -> [String: Any]? {
        guard let parsed = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return Self.error(id: nil, code: -32700, message: "Parse error")
        }
        guard let json = parsed as? [String: Any] else {
            let what = parsed is [Any] ? "Batch requests are not supported" : "Invalid Request: not a JSON object"
            return Self.error(id: nil, code: -32600, message: what)
        }
        guard let method = json["method"] as? String else {
            // A response to something we sent, or garbage. We send no requests.
            return nil
        }
        // JSON-RPC: a message without an id is a notification and never gets
        // a reply, not even an error.
        guard let id = json["id"], !(id is NSNull) else {
            if method != "notifications/initialized" && method != "notifications/cancelled" {
                logStderr("ignoring notification \(method)")
            }
            return nil
        }
        let params = json["params"] as? [String: Any] ?? [:]

        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String
            let version = requested.flatMap { Self.supportedProtocolVersions.contains($0) ? $0 : nil }
                ?? Self.supportedProtocolVersions[0]
            return Self.result(id: id, [
                "protocolVersion": version,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": Self.name, "version": Self.version],
            ])

        case "ping":
            return Self.result(id: id, [:])

        case "tools/list":
            return Self.result(id: id, ["tools": tools.definitions])

        case "tools/call":
            guard let name = params["name"] as? String else {
                return Self.error(id: id, code: -32602, message: "Invalid params: missing tool name")
            }
            if let given = params["arguments"], !(given is NSNull), !(given is [String: Any]) {
                return Self.error(id: id, code: -32602, message: "Invalid params: arguments must be an object")
            }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            do {
                let text = try await tools.call(name, arguments: arguments)
                return Self.result(id: id, ["content": [["type": "text", "text": text]], "isError": false])
            } catch let e as ToolError {
                return Self.result(id: id, ["content": [["type": "text", "text": e.message]], "isError": true])
            } catch ToolLookupError.unknownTool(let n) {
                return Self.error(id: id, code: -32602, message: "Unknown tool: \(n)")
            } catch {
                return Self.result(id: id, ["content": [["type": "text", "text": "Unexpected error: \(error.localizedDescription)"]], "isError": true])
            }

        default:
            return Self.error(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func send(_ object: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else {
            logStderr("failed to encode a reply")
            return
        }
        data.append(0x0A)
        write(data)
    }

    static func result(id: Any, _ result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    static func error(id: Any?, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": code, "message": message]]
    }
}

/// Diagnostics go to stderr, which Claude Desktop keeps in its MCP log.
/// Never log event contents: that log is not somewhere calendar data belongs.
public func logStderr(_ message: String) {
    fputs("[eventkit-mcp] \(message)\n", stderr)
}

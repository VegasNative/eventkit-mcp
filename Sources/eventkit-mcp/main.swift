import EventKitMCPCore

// Started by Claude Desktop (or any MCP client) as a subprocess. It speaks
// MCP on stdin/stdout and opens no network connections or files.
let server = MCPServer(tools: CalendarTools())
await server.run()

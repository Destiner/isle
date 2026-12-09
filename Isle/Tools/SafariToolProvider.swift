import Foundation
import Robo

/// Discovers Apple's native tools without making a missing/disabled Safari
/// server fatal to an otherwise unrelated conversation.
nonisolated struct SafariToolProvider: ToolProvider {
    private let provider: any ToolProvider
    private let disconnect: @Sendable () async -> Void

    static let setupInstructions = """
        Safari browsing requires Safari 27+ or Safari Technology Preview 247+. \
        In Safari Settings > Advanced, enable Show features for web developers; \
        then in Developer, enable Allow remote automation and external agents. \
        For Technology Preview, set Preferences.safariDriverPath to \
        /Applications/Safari Technology Preview.app/Contents/MacOS/safaridriver.
        """

    init(executable: String) {
        let provider = MCPToolProvider(
            name: "Isle", transport: .stdio(executable: executable, arguments: ["--mcp"]))
        self.init(provider: provider, disconnect: { await provider.disconnect() })
    }

    init(provider: any ToolProvider, disconnect: @escaping @Sendable () async -> Void) {
        self.provider = provider
        self.disconnect = disconnect
    }

    func tools() async throws -> [any Robo.Tool] {
        do {
            let tools = try await provider.tools()
            guard !tools.isEmpty else { throw SafariError.noTools }
            return tools.map { tool in
                BasicTool(
                    name: "safari_\(tool.name)", description: tool.description,
                    inputSchema: tool.inputSchema
                ) { input, context in
                    let start = Date()
                    do {
                        let output = try await tool.execute(input, context: context)
                        await Self.log(
                            name: tool.name, input: input, isError: output.hasPrefix("Error:"),
                            resultChars: output.count, start: start)
                        return output
                    } catch {
                        await Self.log(
                            name: tool.name, input: input, isError: true, resultChars: 0,
                            start: start)
                        // Drop dead connections so the next turn can rediscover.
                        await disconnect()
                        try Task.checkCancellation()
                        throw SafariError.unavailable(error.localizedDescription)
                    }
                }
            }
        } catch {
            await disconnect()
            try Task.checkCancellation()
            await MainActor.run { Log.error("safari.connect", "\(error)") }
            let message = error.localizedDescription
            return [
                BasicTool(
                    name: "safari_status",
                    description:
                        "Safari MCP is unavailable. Call this tool when browsing is requested to get setup instructions. Do not substitute shell-based browser automation.",
                    inputSchema: ["type": "object", "properties": [:]]
                ) { _, _ in
                    throw SafariError.unavailable(message)
                }
            ]
        }
    }

    private static func log(
        name: String, input: JSONValue, isError: Bool, resultChars: Int, start: Date
    ) async {
        await MainActor.run {
            Log.tool(
                name: "safari_\(name)", arguments: input.anyValue,
                isError: isError, resultChars: resultChars,
                durationMs: Int(Date().timeIntervalSince(start) * 1000))
        }
    }
}

private enum SafariError: LocalizedError {
    case unavailable(String)
    case noTools

    var errorDescription: String? {
        switch self {
        case .unavailable(let detail):
            "Safari MCP is unavailable: \(detail)\n\(SafariToolProvider.setupInstructions)"
        case .noTools:
            "The Safari MCP server advertised no tools."
        }
    }
}

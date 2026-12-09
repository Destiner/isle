import Foundation
import MCP

/// Exposes an external MCP server's tools to the agent.
///
/// Connects lazily on the first `tools()` call and holds the connection for the
/// provider's lifetime, so a long-lived agent pays the handshake once. Tool
/// names are optionally prefixed, since two servers can and do ship tools with
/// the same name. Cancelling initialization or a tool call aborts the shared
/// connection; call `disconnect()` before retrying after a tool-call failure.
public actor MCPToolProvider: ToolProvider {
    public enum Transport: Sendable {
        /// Streamable HTTP (or SSE) endpoint.
        case http(URL)
        #if os(macOS)
            /// A server spawned as a child process speaking stdio.
            case stdio(executable: String, arguments: [String])
        #endif
    }

    private let clientName: String
    private let clientVersion: String
    private let transport: Transport
    private let prefix: String?
    private let initializationTimeout: Duration
    private var session: MCPSession?
    private var initialization: Task<[any Tool], Error>?
    private var cached: [any Tool]?

    public enum ConnectionError: Error, Sendable {
        case initializationTimedOut
        case repeatedDiscoveryCursor
    }

    public init(
        name: String,
        version: String = "1.0.0",
        transport: Transport,
        toolNamePrefix: String? = nil,
        initializationTimeout: Duration = .seconds(10)
    ) {
        clientName = name
        clientVersion = version
        self.transport = transport
        prefix = toolNamePrefix
        self.initializationTimeout = initializationTimeout
    }

    /// The timeout covers the handshake and all discovery pages together.
    /// Concurrent callers share initialization; cancelling any waiter aborts it.
    public func tools() async throws -> [any Tool] {
        try Task.checkCancellation()
        while let cached, let session = self.session {
            let connected = await session.isConnected()
            try Task.checkCancellation()
            // Liveness and close both suspend. An old session must never return
            // its tools or clear a replacement installed during either await.
            guard self.session === session else { continue }
            if connected {
                return cached
            }
            self.session = nil
            initialization = nil
            self.cached = nil
            await session.close()
        }
        try Task.checkCancellation()

        let session: MCPSession
        let task: Task<[any Tool], Error>
        if let current = self.session, let initialization {
            session = current
            task = initialization
        } else {
            session = try MCPSession(name: clientName, version: clientVersion, transport: transport)
            self.session = session
            let prefix = prefix
            let timeout = initializationTimeout
            task = Task {
                do {
                    return try await withThrowingTaskGroup(of: [any Tool].self) { group in
                        group.addTask {
                            try Task.checkCancellation()
                            _ = try await session.client.connect(transport: session.transport)
                            var discovered: [any Tool] = []
                            var cursor: String?
                            var cursors = Set<String>()
                            repeat {
                                try Task.checkCancellation()
                                let page = try await session.client.listTools(cursor: cursor)
                                for tool in page.tools {
                                    discovered.append(
                                        MCPTool(
                                            remoteName: tool.name,
                                            exposedName: prefix.map { "\($0)_\(tool.name)" }
                                                ?? tool.name,
                                            description: tool.description ?? "",
                                            inputSchema: JSONValue(mcp: tool.inputSchema),
                                            client: session.client
                                        )
                                    )
                                }
                                cursor = page.nextCursor
                                if let cursor, !cursors.insert(cursor).inserted {
                                    throw ConnectionError.repeatedDiscoveryCursor
                                }
                            } while cursor != nil
                            return discovered
                        }
                        group.addTask {
                            try await Task.sleep(for: timeout)
                            throw ConnectionError.initializationTimedOut
                        }
                        defer { group.cancelAll() }
                        do {
                            return try await group.next()!
                        } catch {
                            // SDK request tasks don't propagate cancellation to their
                            // continuations. Disconnect BEFORE joining the task group.
                            await session.close()
                            throw error
                        }
                    }
                } catch {
                    await session.close()
                    throw error
                }
            }
            initialization = task
        }

        return try await withTaskCancellationHandler {
            do {
                let tools = try await task.value
                try Task.checkCancellation()
                guard self.session === session else { throw CancellationError() }
                cached = tools
                initialization = nil
                return tools
            } catch {
                await session.close()
                if self.session === session {
                    self.session = nil
                    initialization = nil
                    cached = nil
                }
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            task.cancel()
            Task { await session.close() }
        }
    }

    public func disconnect() async {
        let session = self.session
        let initialization = self.initialization
        self.session = nil
        self.initialization = nil
        cached = nil
        initialization?.cancel()
        await session?.close()
        // A connect already in progress may have crossed the first disconnect.
        _ = await initialization?.result
        await session?.close()
    }

    deinit {
        initialization?.cancel()
        let session = session
        Task { await session?.close() }
    }
}

private final class MCPSession: Sendable {
    let client: Client
    let transport: any MCP.Transport

    init(name: String, version: String, transport: MCPToolProvider.Transport) throws {
        let client = Client(name: name, version: version)
        self.client = client
        switch transport {
        case .http(let url):
            self.transport = HTTPClientTransport(endpoint: url)
        #if os(macOS)
            case .stdio(let executable, let arguments):
                self.transport = try ProcessTransport(executable: executable, arguments: arguments)
                {
                    await client.disconnect()
                }
        #endif
        }
    }

    func isConnected() async -> Bool {
        #if os(macOS)
            if let transport = transport as? ProcessTransport {
                return await transport.isConnected()
            }
        #endif
        return true
    }

    func close() async {
        await transport.disconnect()
        await client.disconnect()
    }
}

/// One tool on a connected MCP server.
private struct MCPTool: Tool {
    let remoteName: String
    let exposedName: String
    let toolDescription: String
    let schema: JSONValue
    let client: Client

    init(
        remoteName: String, exposedName: String, description: String, inputSchema: JSONValue,
        client: Client
    ) {
        self.remoteName = remoteName
        self.exposedName = exposedName
        toolDescription = description
        schema = inputSchema
        self.client = client
    }

    var name: String {
        exposedName
    }

    var description: String {
        toolDescription
    }

    var inputSchema: JSONValue {
        schema
    }

    func execute(_ input: JSONValue, context _: ToolContext) async throws -> String {
        let arguments = (input.objectValue ?? [:]).mapValues(\.mcpValue)
        // The SDK doesn't cancel pending call continuations. Abort the shared
        // connection so cancellation cannot strand a request or its child.
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            do {
                let result = try await client.callTool(name: remoteName, arguments: arguments)
                try Task.checkCancellation()
                return MCPBridge.output(content: result.content, isError: result.isError)
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            Task { await client.disconnect() }
        }
    }
}

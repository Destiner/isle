import Foundation
import Robo
import Testing

@testable import Isle

struct SafariToolProviderTests {
    private let context = ToolContext(cwd: "/tmp", searchWeb: { _, _ in [] })

    @Test func preservesDiscoveredSchemasAndDispatchesToNativeTools() async throws {
        let schema: JSONValue = [
            "type": "object", "properties": ["url": ["type": "string"]], "required": ["url"],
        ]
        let native = BasicTool(
            name: "navigate_to_url", description: "Navigate in Safari", inputSchema: schema
        ) { input, _ in input["url"]?.stringValue ?? "missing" }
        let provider = SafariToolProvider(provider: StaticToolProvider([native]), disconnect: {})
        let tools = try await provider.tools()
        let tool = try #require(tools.first)
        #expect(tool.name == "safari_navigate_to_url")
        #expect(tool.description == native.description)
        #expect(tool.inputSchema == schema)
        #expect(
            try await tool.execute(["url": "https://example.com"], context: context)
                == "https://example.com")
    }

    @Test func unavailableServerDoesNotFailToolResolutionAndCanRecoverNextTurn() async throws {
        let native = BasicTool(name: "page_info", description: "Info", inputSchema: [:]) { _, _ in
            "page"
        }
        let remote = StubProvider(tools: [native], failures: 1)
        let cleanup = CleanupCounter()
        let provider = SafariToolProvider(provider: remote, disconnect: { await cleanup.record() })
        let tools = try await provider.tools()
        #expect(tools.map(\.name) == ["safari_status"])
        do {
            _ = try await tools[0].execute([:], context: context)
            Issue.record("Expected actionable setup error")
        } catch {
            #expect(error.localizedDescription.contains("Safari 27+"))
            #expect(
                error.localizedDescription.contains("Allow remote automation and external agents"))
            #expect(error.localizedDescription.contains("Technology Preview"))
        }
        #expect(await cleanup.count == 1)
        #expect(try await provider.tools().map(\.name) == ["safari_page_info"])
    }

    @Test func missingSafariDriverFailsSoftly() async throws {
        let provider = SafariToolProvider(executable: "/no/such/safaridriver")
        #expect(try await provider.tools().map(\.name) == ["safari_status"])
    }

    @Test func emptyDiscoveryIsReportedAsUnavailable() async throws {
        let provider = SafariToolProvider(provider: StaticToolProvider([]), disconnect: {})
        #expect(try await provider.tools().map(\.name) == ["safari_status"])
    }

    @Test func cancellationIsNotConvertedToAnUnavailableTool() async throws {
        let provider = SafariToolProvider(provider: CancelledProvider(), disconnect: {})
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await provider.tools()
        }
        do {
            _ = try await task.value
            Issue.record("Expected cancellation")
        } catch is CancellationError {
        }
    }

    @Test func brokenToolConnectionIsCleanedUpForTheNextTurn() async throws {
        let native = BasicTool(name: "page_info", description: "Info", inputSchema: [:]) { _, _ in
            throw StubError.disconnected
        }
        let cleanup = CleanupCounter()
        let provider = SafariToolProvider(
            provider: StaticToolProvider([native]), disconnect: { await cleanup.record() })
        let tool = try #require(try await provider.tools().first)
        do {
            _ = try await tool.execute([:], context: context)
            Issue.record("Expected connection error")
        } catch {
            #expect(error.localizedDescription.contains("Safari MCP is unavailable"))
        }
        #expect(await cleanup.count == 1)
    }

    @Test @MainActor func allSafariToolsHaveBrowserActivityIncludingNamesContainingOtherFamilies() {
        for name in [
            "safari_navigate_to_url", "safari_page_interactions", "safari_browser_console_messages",
            "safari_status",
        ] {
            let activity = ToolPresentation.activity(forTool: name)
            #expect(activity.icon == "safari")
            #expect(activity.label == "Browsing…")
        }
    }

    private actor StubProvider: ToolProvider {
        let values: [any Robo.Tool]
        var failures: Int

        init(tools: [any Robo.Tool], failures: Int) {
            values = tools
            self.failures = failures
        }

        func tools() throws -> [any Robo.Tool] {
            if failures > 0 {
                failures -= 1
                throw StubError.disconnected
            }
            return values
        }
    }

    private struct CancelledProvider: ToolProvider {
        func tools() throws -> [any Robo.Tool] { throw CancellationError() }
    }

    private actor CleanupCounter {
        var count = 0
        func record() { count += 1 }
    }

    private enum StubError: Error { case disconnected }
}

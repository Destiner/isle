#if os(macOS)
    import Darwin
    import Foundation
    @testable import Robo
    import XCTest

    final class MCPToolProviderTests: XCTestCase {
        private var directory: URL!

        override func setUpWithError() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(
                UUID().uuidString
            )
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true
            )
        }

        override func tearDownWithError() throws {
            try? FileManager.default.removeItem(at: directory)
        }

        private func provider(_ mode: String = "normal", timeout: Duration = .seconds(2))
            -> MCPToolProvider
        {
            MCPToolProvider(
                name: "test",
                transport: .stdio(
                    executable: "/usr/bin/python3",
                    arguments: [
                        "-u", "-c", Self.server, directory.path, mode,
                    ]
                ), toolNamePrefix: "fixture", initializationTimeout: timeout
            )
        }

        private func waitFor(
            _ condition: () throws -> Bool, file: StaticString = #filePath, line: UInt = #line
        ) async throws {
            for _ in 0..<300 {
                if try condition() {
                    return
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("Condition did not become true", file: file, line: line)
        }

        private func pid() throws -> pid_t {
            let text = try String(
                contentsOf: directory.appendingPathComponent("pid"), encoding: .utf8
            )
            return try XCTUnwrap(Int32(text))
        }

        private func waitForExit(_ pid: pid_t) async throws {
            try await waitFor { kill(pid, 0) == -1 && errno == ESRCH }
        }

        func testDiscoveryPaginationExecutionAndDisconnect() async throws {
            let provider = provider()
            async let first = provider.tools()
            async let second = provider.tools()
            let (tools, sameTools) = try await (first, second)
            XCTAssertEqual(tools.map(\.name), ["fixture_echo", "fixture_second"])
            XCTAssertEqual(sameTools.map(\.name), tools.map(\.name))
            let result = try await tools[0].execute(
                .object(["text": .string("hello")]),
                context: ToolContext(cwd: "/tmp", searchWeb: { _, _ in [] })
            )
            XCTAssertEqual(result, "hello")
            let pid = try pid()
            await provider.disconnect()
            await provider.disconnect()
            try await waitForExit(pid)
            do {
                _ = try await tools[0].execute(
                    .object([:]), context: ToolContext(cwd: "/tmp", searchWeb: { _, _ in [] })
                )
                XCTFail("Old tools must not reconnect a disconnected client")
            } catch {}
            // Explicit disconnect permits a new connection and fresh discovery.
            _ = try await provider.tools()
            let replacement = try self.pid()
            XCTAssertNotEqual(replacement, pid)
            await provider.disconnect()
            try await waitForExit(replacement)
        }

        func testExitBetweenTurnsReconnectsBeforeReturningCachedTools() async throws {
            let provider = provider("exit-after-discovery-once")
            let oldTools = try await provider.tools()
            XCTAssertEqual(oldTools.map(\.name), ["fixture_echo", "fixture_second"])
            let oldPID = try pid()
            try Data().write(to: directory.appendingPathComponent("exit-now"))
            try await waitForExit(oldPID)

            let tools = try await provider.tools()
            let replacementPID = try pid()
            XCTAssertNotEqual(replacementPID, oldPID)
            let result = try await tools[0].execute(
                .object(["text": .string("reconnected")]),
                context: ToolContext(cwd: "/tmp", searchWeb: { _, _ in [] })
            )
            XCTAssertEqual(result, "reconnected")
            do {
                _ = try await oldTools[0].execute(
                    .object([:]), context: ToolContext(cwd: "/tmp", searchWeb: { _, _ in [] })
                )
                XCTFail("Retained tools must remain bound to the dead session")
            } catch {}
            await provider.disconnect()
            try await waitForExit(replacementPID)
        }

        func testOldInitializationCleanupDoesNotDisconnectReplacement() async throws {
            let provider = provider("hang-first-list", timeout: .seconds(30))
            let old = Task { try await provider.tools() }
            try await waitFor {
                FileManager.default.fileExists(
                    atPath: self.directory.appendingPathComponent("ready").path
                )
            }
            let oldPID = try pid()
            let disconnect = Task { await provider.disconnect() }
            try await waitForExit(oldPID)
            let tools = try await provider.tools()
            let replacementPID = try pid()
            XCTAssertNotEqual(replacementPID, oldPID)
            old.cancel()
            _ = await old.result
            await disconnect.value
            let cachedTools = try await provider.tools()
            XCTAssertEqual(cachedTools.map(\.name), tools.map(\.name))
            XCTAssertEqual(try pid(), replacementPID)
            let result = try await cachedTools[0].execute(
                .object(["text": .string("still connected")]),
                context: ToolContext(cwd: "/tmp", searchWeb: { _, _ in [] })
            )
            XCTAssertEqual(result, "still connected")
            await provider.disconnect()
            try await waitForExit(replacementPID)
        }

        func testImmediateExitAndEOFBeforeInitialization() async throws {
            for mode in ["exit", "eof"] {
                let provider = provider(mode)
                let start = ContinuousClock.now
                do {
                    _ = try await provider.tools()
                    XCTFail("Expected startup failure")
                } catch {}
                XCTAssertLessThan(start.duration(to: .now), .seconds(1))
                try await waitForExit(pid())
                await provider.disconnect()
            }
        }

        func testLaunchFailure() async throws {
            let provider = MCPToolProvider(
                name: "test", transport: .stdio(executable: "/no/such/mcp-server", arguments: [])
            )
            do {
                _ = try await provider.tools()
                XCTFail("Expected launch error")
            } catch {}
            await provider.disconnect()
        }

        func testHandshakeAndDiscoveryTimeoutsKillUncooperativeChild() async throws {
            for mode in ["hang-initialize", "hang-list"] {
                let provider = provider(mode, timeout: .milliseconds(200))
                let start = ContinuousClock.now
                do {
                    _ = try await provider.tools()
                    XCTFail("Expected timeout")
                } catch MCPToolProvider.ConnectionError.initializationTimedOut {}
                XCTAssertLessThan(start.duration(to: .now), .seconds(2))
                try await waitForExit(pid())
            }
        }

        func testCancellationDuringHandshakeAndDiscovery() async throws {
            for mode in ["hang-initialize", "hang-list"] {
                let provider = provider(mode, timeout: .seconds(30))
                let task = Task { try await provider.tools() }
                try await waitFor {
                    FileManager.default.fileExists(
                        atPath: self.directory.appendingPathComponent("ready").path
                    )
                }
                let pid = try pid()
                task.cancel()
                let start = ContinuousClock.now
                do {
                    _ = try await task.value
                    XCTFail("Expected cancellation")
                } catch {}
                XCTAssertLessThan(start.duration(to: .now), .seconds(2))
                try await waitForExit(pid)
                try FileManager.default.removeItem(at: directory.appendingPathComponent("ready"))
            }
        }

        func testDisconnectWhileDiscoveryIsPending() async throws {
            let provider = provider("hang-list", timeout: .seconds(30))
            let task = Task { try await provider.tools() }
            try await waitFor {
                FileManager.default.fileExists(
                    atPath: self.directory.appendingPathComponent("ready").path
                )
            }
            let pid = try pid()
            await provider.disconnect()
            do {
                _ = try await task.value
                XCTFail("Expected disconnected initialization")
            } catch {}
            try await waitForExit(pid)
        }

        func testFailedDiscoveryAndRepeatedCursorCleanUp() async throws {
            for mode in ["error-list", "repeat-cursor", "exit-list"] {
                let provider = provider(mode)
                do {
                    _ = try await provider.tools()
                    XCTFail("Expected discovery failure")
                } catch {}
                try await waitForExit(pid())
            }
        }

        func testReleaseStopsChildEvenWhenToolsAreRetained() async throws {
            var provider: MCPToolProvider? = provider("ignore-term")
            let discovered = try await provider?.tools()
            let tools = try XCTUnwrap(discovered)
            let pid = try pid()
            provider = nil
            try await waitForExit(pid)
            XCTAssertEqual(tools.count, 2)
        }

        func testServerExitDuringExecutionFailsPendingRequest() async throws {
            let provider = provider("exit-call")
            let tools = try await provider.tools()
            do {
                _ = try await tools[0].execute(
                    .object([:]), context: ToolContext(cwd: "/tmp", searchWeb: { _, _ in [] })
                )
                XCTFail("Expected EOF failure")
            } catch {}
            try await waitForExit(pid())
            await provider.disconnect()
        }

        func testCancelOrDisconnectDuringUnresponsiveToolCall() async throws {
            for cancel in [false, true] {
                let provider = provider("hang-call")
                let tool = try await provider.tools()[0]
                let task = Task {
                    try await tool.execute(
                        .object([:]), context: ToolContext(cwd: "/tmp", searchWeb: { _, _ in [] })
                    )
                }
                try await waitFor {
                    FileManager.default.fileExists(
                        atPath: self.directory.appendingPathComponent("ready").path
                    )
                }
                if cancel {
                    task.cancel()
                } else {
                    await provider.disconnect()
                }
                do {
                    _ = try await task.value
                    XCTFail("Expected interrupted call")
                } catch {}
                try await waitForExit(pid())
                await provider.disconnect()
                try FileManager.default.removeItem(at: directory.appendingPathComponent("ready"))
            }
        }

        func testConcurrentLargeRequestsDoNotInterleaveOnBackpressure() async throws {
            let provider = provider()
            let tool = try await provider.tools()[0]
            let context = ToolContext(cwd: "/tmp", searchWeb: { _, _ in [] })
            let a = String(repeating: "a", count: 100_000)
            let b = String(repeating: "b", count: 100_000)
            async let first = tool.execute(.object(["text": .string(a)]), context: context)
            async let second = tool.execute(.object(["text": .string(b)]), context: context)
            let results = try await (first, second)
            XCTAssertEqual(results.0, a)
            XCTAssertEqual(results.1, b)
            await provider.disconnect()
            try await waitForExit(pid())
        }

        func testDisconnectAndCancellationUnblockFullStdinPipe() async throws {
            for cancel in [false, true] {
                let transport = try ProcessTransport(
                    executable: "/usr/bin/python3",
                    arguments: ["-u", "-c", Self.server, directory.path, "hang-initialize"],
                    onEnd: {}
                )
                try await transport.connect()
                // The fixture reads one line then stops reading stdin.
                try await transport.send(Data(#"{"id":1,"method":"initialize"}"#.utf8))
                try await waitFor {
                    FileManager.default.fileExists(
                        atPath: self.directory.appendingPathComponent("ready").path
                    )
                }
                let task = Task { try await transport.send(Data(repeating: 65, count: 4_000_000)) }
                try await Task.sleep(for: .milliseconds(50))
                if cancel {
                    task.cancel()
                } else {
                    await transport.disconnect()
                }
                do {
                    try await task.value
                    XCTFail("Expected interrupted write")
                } catch {}
                await transport.disconnect()
                try await waitForExit(pid())
                try FileManager.default.removeItem(at: directory.appendingPathComponent("ready"))
            }
        }

        func testRepeatedFailedStartsDoNotLeakDescriptors() async throws {
            let warmup = provider("exit")
            do { _ = try await warmup.tools() } catch {}
            try await waitForExit(pid())
            let before = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count
            for _ in 0..<8 {
                let provider = provider("exit")
                do {
                    _ = try await provider.tools()
                    XCTFail("Expected EOF")
                } catch {}
                try await waitForExit(pid())
            }
            let after = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count
            XCTAssertLessThanOrEqual(after, before + 2)
        }

        private static let server = #"""
            import json, os, signal, sys, time
            root, mode = sys.argv[1:]
            if mode in ('exit-after-discovery-once', 'hang-first-list'):
                marker = root + '/started'
                if os.path.exists(marker):
                    mode = 'normal'
                else:
                    with open(marker, 'w') as f: f.write('started')
                    if mode == 'hang-first-list': mode = 'hang-list'
            with open(root + '/pid', 'w') as f: f.write(str(os.getpid()))
            if mode == 'exit': sys.exit(1)
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            if mode == 'eof':
                os.close(1)
                time.sleep(60)

            def hang():
                with open(root + '/ready', 'w') as f: f.write('ready')
                time.sleep(60)

            for line in sys.stdin:
                request = json.loads(line)
                method = request.get('method')
                if 'id' not in request: continue
                if method == 'initialize':
                    if mode == 'hang-initialize': hang()
                    result = {'protocolVersion': request['params']['protocolVersion'],
                              'capabilities': {'tools': {}}, 'serverInfo': {'name': 'fixture', 'version': '1'}}
                elif method == 'tools/list':
                    if mode == 'hang-list': hang()
                    if mode == 'exit-list': sys.exit(1)
                    if mode == 'error-list':
                        print(json.dumps({'jsonrpc':'2.0', 'id':request['id'], 'error':{'code':-32603, 'message':'discovery failed'}}), flush=True)
                        continue
                    second = request.get('params', {}).get('cursor') == 'page2'
                    result = {'tools':[{'name': 'second' if second else 'echo', 'inputSchema':{'type':'object'}}]}
                    if not second or mode == 'repeat-cursor': result['nextCursor'] = 'page2'
                elif method == 'tools/call':
                    if mode == 'exit-call': sys.exit(1)
                    if mode == 'hang-call': hang()
                    result = {'content':[{'type':'text', 'text':request['params']['arguments'].get('text', '')}]}
                else:
                    result = {}
                print(json.dumps({'jsonrpc':'2.0', 'id':request['id'], 'result':result}), flush=True)
                if mode == 'exit-after-discovery-once' and method == 'tools/list' and second:
                    while not os.path.exists(root + '/exit-now'): time.sleep(0.01)
                    sys.exit(0)
            if mode == 'ignore-term': time.sleep(60)
            """#
    }
#endif

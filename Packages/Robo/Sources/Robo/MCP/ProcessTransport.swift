#if os(macOS)
    import Darwin
    import Foundation
    import Logging
    import MCP

    /// Owns both ends in the parent. The child-facing ends must close immediately
    /// after launch, otherwise a dead child never produces EOF in the parent.
    private final class MCPChild: @unchecked Sendable {
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        private let lock = NSLock()
        private var stopped = false

        init(executable: String, arguments: [String]) throws {
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.standardInput = input
            process.standardOutput = output
            // Inherit stderr: never leave an undrained diagnostics pipe.
            do {
                try process.run()
                try input.fileHandleForReading.close()
                try output.fileHandleForWriting.close()
                for fd in [
                    input.fileHandleForWriting.fileDescriptor,
                    output.fileHandleForReading.fileDescriptor,
                ] {
                    guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) != -1 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                }
                guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1
                else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            } catch {
                stop()
                throw error
            }
        }

        func stop() {
            lock.lock()
            defer { lock.unlock() }
            guard !stopped else { return }
            stopped = true
            try? input.fileHandleForReading.close()
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
            guard process.isRunning else { return }
            process.terminate()
            let process = process
            // Do not block an actor/executor on waitUntilExit, including for servers
            // which ignore EOF and SIGTERM. Foundation reaps the direct child.
            Task.detached {
                try? await Task.sleep(for: .milliseconds(250))
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
        }

        deinit { stop() }
    }

    /// The SDK stdio transport doesn't own descriptors, and its clean EOF doesn't
    /// fail pending requests. Keep ownership and terminal errors together here.
    actor ProcessTransport: MCP.Transport {
        nonisolated let logger = Logger(label: "robo.mcp.stdio")
        private let child: MCPChild
        private let stream: AsyncThrowingStream<Data, Error>
        private let continuation: AsyncThrowingStream<Data, Error>.Continuation
        private var reader: Task<Void, Never>?
        private var closed = false
        private let onEnd: @Sendable () async -> Void

        init(executable: String, arguments: [String], onEnd: @escaping @Sendable () async -> Void)
            throws
        {
            child = try MCPChild(executable: executable, arguments: arguments)
            (stream, continuation) = AsyncThrowingStream.makeStream()
            self.onEnd = onEnd
        }

        func connect() throws {
            guard !closed else { throw CancellationError() }
            guard reader == nil else { return }
            reader = Task { [weak self] in
                while !Task.isCancelled {
                    guard let keepReading = await self?.readAvailable(), keepReading else { return }
                    do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
                }
            }
        }

        /// Probe stdout as well as the reader's state: EOF may have arrived since
        /// its last poll, including while no MCP request was in flight.
        func isConnected() -> Bool {
            guard !closed else { return false }
            guard child.process.isRunning else {
                end(MCPError.internalError("MCP server exited"))
                return false
            }
            return readAvailable()
        }

        private var pending = Data()

        private func readAvailable() -> Bool {
            guard !closed else { return false }
            var buffer = [UInt8](repeating: 0, count: 8192)
            let count = Darwin.read(
                child.output.fileHandleForReading.fileDescriptor, &buffer, buffer.count
            )
            if count < 0 && (errno == EAGAIN || errno == EINTR) {
                return true
            }
            guard count > 0 else {
                end(MCPError.internalError("MCP server closed stdout"))
                return false
            }
            pending.append(contentsOf: buffer.prefix(count))
            while let newline = pending.firstIndex(of: 10) {
                let line = pending[..<newline]
                if !line.isEmpty {
                    continuation.yield(Data(line))
                }
                pending.removeSubrange(...newline)
            }
            return true
        }

        private var lastSend: Task<Void, Error>?

        func send(_ data: Data) async throws {
            // A write may suspend on backpressure. Preserve whole-message ordering
            // when the SDK sends requests/notifications concurrently.
            let previous = lastSend
            let task = Task {
                _ = try? await previous?.value
                try Task.checkCancellation()
                try await writeMessage(data)
            }
            lastSend = task
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        }

        private func writeMessage(_ data: Data) async throws {
            var message = data
            message.append(10)
            var offset = 0
            while offset < message.count {
                try Task.checkCancellation()
                guard !closed else { throw MCPError.internalError("MCP transport disconnected") }
                let count = message.withUnsafeBytes {
                    Darwin.write(
                        child.input.fileHandleForWriting.fileDescriptor,
                        $0.baseAddress!.advanced(by: offset),
                        message.count - offset
                    )
                }
                if count > 0 {
                    offset += count
                    continue
                }
                if count < 0, errno == EAGAIN || errno == EINTR {
                    try await Task.sleep(for: .milliseconds(10))
                    continue
                }
                let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                end(error)
                throw error
            }
        }

        private func end(_ error: Error) {
            guard !closed else { return }
            closed = true
            reader?.cancel()
            reader = nil
            child.stop()
            continuation.finish(throwing: error)
            let onEnd = onEnd
            Task { await onEnd() }
        }

        func disconnect() {
            guard !closed else { return }
            closed = true
            reader?.cancel()
            reader = nil
            child.stop()
            continuation.finish(throwing: CancellationError())
        }

        func receive() -> AsyncThrowingStream<Data, Error> {
            stream
        }

        deinit {
            reader?.cancel()
            continuation.finish()
            child.stop()
        }
    }
#endif

import Foundation
import MCP
import XCTest

@testable import Robo

final class MCPBridgeTests: XCTestCase {
    func testImagesAreSavedAsDistinctReadableFiles() throws {
        let bytes = Data([0, 1, 2, 255])
        let image = MCP.Tool.Content.image(
            data: bytes.base64EncodedString(), mimeType: "image/png", annotations: nil, _meta: nil)
        let lines = MCPBridge.text(from: [image, image]).components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 2)
        let prefix = "(image: image/png; path: "
        let paths = lines.map { line in
            XCTAssertTrue(line.hasPrefix(prefix))
            XCTAssertTrue(line.hasSuffix(")"))
            return String(line.dropFirst(prefix.count).dropLast())
        }
        defer {
            for path in paths { try? FileManager.default.removeItem(atPath: path) }
        }
        XCTAssertNotEqual(paths[0], paths[1])
        for path in paths {
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), bytes)
        }
    }

    func testInvalidBase64AndWriteFailureAreReported() {
        let invalid = MCP.Tool.Content.image(
            data: "not base64!", mimeType: "image/png", annotations: nil, _meta: nil)
        XCTAssertEqual(MCPBridge.text(from: [invalid]), "(image: image/png; invalid base64 data)")

        let valid = MCP.Tool.Content.image(
            data: "YQ==", mimeType: "image/jpeg", annotations: nil, _meta: nil)
        let missingDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathComponent("missing")
        XCTAssertEqual(
            MCPBridge.text(from: [valid], temporaryDirectory: missingDirectory),
            "(image: image/jpeg; could not save image)")
    }

    func testTextAndErrorOutputRemainUnchanged() {
        let text = MCP.Tool.Content.text(text: "hello", annotations: nil, _meta: nil)
        XCTAssertEqual(MCPBridge.text(from: [text, text]), "hello\nhello")
        XCTAssertEqual(MCPBridge.output(content: [text], isError: true), "Error: hello")
        XCTAssertEqual(
            MCPBridge.output(content: [], isError: true), "Error: the tool reported a failure.")
        XCTAssertEqual(MCPBridge.output(content: [], isError: false), "(no output)")
    }
}

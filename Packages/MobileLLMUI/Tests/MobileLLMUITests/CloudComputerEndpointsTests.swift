// SPDX-License-Identifier: MIT

import XCTest
@testable import MobileLLMUI

final class CloudComputerEndpointsTests: XCTestCase {

    func testBaseURLStripsSandboxAPIPrefix() throws {
        let standard = try XCTUnwrap(URL(string: "https://user-space.hf.space/sandbox-api"))
        XCTAssertEqual(CloudComputerEndpoints.baseURL(from: standard)?.absoluteString, "https://user-space.hf.space")

        let trailing = try XCTUnwrap(URL(string: "https://user-space.hf.space/sandbox-api/"))
        XCTAssertEqual(CloudComputerEndpoints.baseURL(from: trailing)?.absoluteString, "https://user-space.hf.space")

        let nested = try XCTUnwrap(URL(string: "https://example.com/hf/sandbox-api"))
        XCTAssertEqual(CloudComputerEndpoints.baseURL(from: nested)?.absoluteString, "https://example.com/hf")
    }

    func testBaseURLReturnsNilForNonSandboxAPIEndpoint() throws {
        let local = try XCTUnwrap(URL(string: "http://127.0.0.1:18281"))
        XCTAssertNil(CloudComputerEndpoints.baseURL(from: local))

        let custom = try XCTUnwrap(URL(string: "https://sandbox.example.com/api"))
        XCTAssertNil(CloudComputerEndpoints.baseURL(from: custom))
    }

    func testTerminalAndDesktopURLDerivation() throws {
        let endpoint = try XCTUnwrap(URL(string: "https://user-space.hf.space/sandbox-api"))
        let terminalURL = try XCTUnwrap(CloudComputerEndpoints.url(for: .terminal, sandboxEndpoint: endpoint, apiKey: "hf_1234567890"))
        XCTAssertEqual(terminalURL.absoluteString, "https://user-space.hf.space/terminal/")

        let desktopURL = try XCTUnwrap(CloudComputerEndpoints.url(for: .desktop, sandboxEndpoint: endpoint, apiKey: "hf_1234567890"))
        let components = try XCTUnwrap(URLComponents(url: desktopURL, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.path, "/desktop/vnc.html")
        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["autoconnect"], "true")
        XCTAssertEqual(query["resize"], "scale")
        XCTAssertEqual(query["path"], "desktop/websockify")
        XCTAssertEqual(query["password"], "hf_12345")
    }

    func testDesktopURLIncludesPrefixInWebsockifyPath() throws {
        let endpoint = try XCTUnwrap(URL(string: "https://example.com/hf/sandbox-api"))
        let desktopURL = try XCTUnwrap(CloudComputerEndpoints.url(for: .desktop, sandboxEndpoint: endpoint, apiKey: nil))
        let components = try XCTUnwrap(URLComponents(url: desktopURL, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.path, "/hf/desktop/vnc.html")
        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["path"], "hf/desktop/websockify")
        XCTAssertNil(query["password"])
    }
}

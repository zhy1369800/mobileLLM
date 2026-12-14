// SPDX-License-Identifier: MIT

import XCTest
@testable import MobileLLMUI

final class CloudComputerAppSpaceTests: XCTestCase {

    func testPreviewURLDerivation() throws {
        let standard = try XCTUnwrap(URL(string: "https://user-space.hf.space/sandbox-api"))
        let url = try XCTUnwrap(CloudComputerEndpoints.previewURL(previewPath: "/preview/10000/", sandboxEndpoint: standard))
        XCTAssertEqual(url.absoluteString, "https://user-space.hf.space/preview/10000/")

        let prefixed = try XCTUnwrap(URL(string: "https://example.com/hf/sandbox-api/"))
        let prefixedURL = try XCTUnwrap(CloudComputerEndpoints.previewURL(previewPath: "/preview/10001/", sandboxEndpoint: prefixed))
        XCTAssertEqual(prefixedURL.absoluteString, "https://example.com/hf/preview/10001/")
    }

    func testPreviewURLRejectsUnsafePaths() throws {
        let standard = try XCTUnwrap(URL(string: "https://user-space.hf.space/sandbox-api"))
        XCTAssertNil(CloudComputerEndpoints.previewURL(previewPath: "/desktop/", sandboxEndpoint: standard))
        XCTAssertNil(CloudComputerEndpoints.previewURL(previewPath: "/preview/10000/../secret", sandboxEndpoint: standard))
        XCTAssertNil(CloudComputerEndpoints.previewURL(previewPath: "/preview/10000\\foo", sandboxEndpoint: standard))

        let local = try XCTUnwrap(URL(string: "http://127.0.0.1:18281"))
        XCTAssertNil(CloudComputerEndpoints.previewURL(previewPath: "/preview/10000/", sandboxEndpoint: local))
    }

    func testDecodeAppListResponse() throws {
        let json = """
        {
          "apps": [
            {
              "appID": "demo-web",
              "name": "Demo Web",
              "description": "Mini booking app",
              "icon": "app.dashed",
              "startCommand": "python3 -m http.server $PORT",
              "installCommand": null,
              "sourceWorkspaceID": "11111111-1111-1111-1111-111111111111",
              "fileCount": 3,
              "sourceBytes": 1024,
              "createdAtMS": 1700000000000,
              "updatedAtMS": 1700000001000,
              "running": true,
              "port": 10000,
              "previewPath": "/preview/10000/",
              "startedAtMS": 1700000002000,
              "storageBackend": "bucket"
            }
          ],
          "storageBackend": "bucket",
          "storageDirectory": "/data/apps"
        }
        """
        let decoded = try JSONDecoder().decode(CloudComputerAppListResponse.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.storageBackend, "bucket")
        XCTAssertEqual(decoded.storageDirectory, "/data/apps")
        XCTAssertEqual(decoded.apps.count, 1)
        let item = decoded.apps[0]
        XCTAssertEqual(item.id, "demo-web")
        XCTAssertTrue(item.running)
        XCTAssertEqual(item.port, 10000)
        XCTAssertEqual(item.previewPath, "/preview/10000/")
    }

    func testGatewayTimeoutErrorDescription() {
        let text = CloudComputerAppSpaceError.gatewayTimeout.localizedDescription
        XCTAssertTrue(text.contains("timed out"))
        XCTAssertTrue(text.contains("background"))
    }
}

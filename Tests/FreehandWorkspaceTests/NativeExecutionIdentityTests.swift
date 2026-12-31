import XCTest
import Security
@testable import FreehandWorkspace

@objc private protocol ExecutionEcho {
    func ping(_ reply: @escaping (String) -> Void)
}

private final class EchoListener: NSObject, NSXPCListenerDelegate, ExecutionEcho {
    private let accepted: XCTestExpectation
    init(accepted: XCTestExpectation) { self.accepted = accepted }
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        accepted.fulfill()
        connection.exportedInterface = NSXPCInterface(with: ExecutionEcho.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }
    func ping(_ reply: @escaping (String) -> Void) { reply("fixture") }
}

final class NativeExecutionIdentityTests: XCTestCase {
    func testNoDefaultTeamAndStrictTeamSyntax() {
        XCTAssertNil(NativeExecutionIdentity.configured)
        for team in ["", "abcABC1234", "ABCDEFGHI", "12345678901", "ABC123456\"", "ＡBCDEFGH", "ABC123456\n"] {
            XCTAssertNil(NativeExecutionIdentity(trustedTeam: team))
        }
        XCTAssertNotNil(NativeExecutionIdentity(trustedTeam: "AB12CD34EF"))
    }

    func testAdHocSignatureWithExactRoleIDIsInsufficient() throws {
        let policy = try XCTUnwrap(NativeExecutionIdentity(trustedTeam: "AB12CD34EF"))
        let tmp = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        let folder = URL(fileURLWithPath: tmp).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        for role in [NativeExecutionIdentity.Role.workspace, .helper] {
            let path = folder.appendingPathComponent(role.rawValue)
            try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: path.path)
            let signer = Process()
            signer.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            signer.arguments = ["--force", "--sign", "-", "--timestamp=none", "--identifier", role.rawValue, path.path]
            signer.environment = [:]
            try signer.run()
            signer.waitUntilExit()
            XCTAssertEqual(signer.terminationStatus, 0)
            var ref: SecStaticCode?, requirement: SecRequirement?
            let identifier = "identifier \"\(role.rawValue)\""
            XCTAssertEqual(SecRequirementCreateWithString(identifier as CFString, [], &requirement), errSecSuccess)
            XCTAssertEqual(SecStaticCodeCreateWithPath(path as CFURL, [], &ref), errSecSuccess)
            let code = try XCTUnwrap(ref)
            XCTAssertEqual(SecStaticCodeCheckValidity(code, [], try XCTUnwrap(requirement)), errSecSuccess)
            XCTAssertFalse(policy.accepts(code, as: role))
        }
    }

    func testAdHocPreviewIsNotAServiceIdentity() throws {
        guard let app = ProcessInfo.processInfo.environment["WORKSPACE_TEST_PREVIEW"] else {
            throw XCTSkip("Set WORKSPACE_TEST_PREVIEW to a trusted staged Preview app")
        }
        let policy = try XCTUnwrap(NativeExecutionIdentity(trustedTeam: "AB12CD34EF"))
        for path in [app, app + "/Contents/Helpers/freehand-schedule-helper"] {
            var ref: SecStaticCode?
            XCTAssertEqual(SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &ref), errSecSuccess)
            let code = try XCTUnwrap(ref)
            XCTAssertEqual(SecStaticCodeCheckValidity(code, [], nil), errSecSuccess)
            XCTAssertFalse(policy.accepts(code, as: .workspace))
            XCTAssertFalse(policy.accepts(code, as: .helper))
        }
    }

    func testAnonymousTransportControlAndBothRejectionDirections() throws {
        let policy = try XCTUnwrap(NativeExecutionIdentity(trustedTeam: "AB12CD34EF"))
        // Exercise the two requirements independently. The unguarded echo exists only here.
        for (checkClient, checkServer) in [(false, false), (true, false), (false, true)] {
            let accepted = expectation(description: "delegate reached")
            accepted.isInverted = checkClient
            let delegate = EchoListener(accepted: accepted)
            let listener = checkClient ? policy.listener() : NSXPCListener.anonymous()
            listener.delegate = delegate
            listener.resume()
            let peer = checkServer ? policy.connection(to: listener.endpoint) : NSXPCConnection(listenerEndpoint: listener.endpoint)
            peer.remoteObjectInterface = NSXPCInterface(with: ExecutionEcho.self)
            let response = expectation(description: "ping completed")
            peer.resume()
            let proxy = try XCTUnwrap(peer.remoteObjectProxyWithErrorHandler { _ in
                XCTAssertTrue(checkClient || checkServer)
                response.fulfill()
            } as? ExecutionEcho)
            proxy.ping { value in
                XCTAssertFalse(checkClient || checkServer)
                XCTAssertEqual(value, "fixture")
                response.fulfill()
            }
            withExtendedLifetime(delegate) {
                wait(for: [response], timeout: 4)
                wait(for: [accepted], timeout: checkClient ? 0.2 : 2)
                peer.invalidate()
                listener.invalidate()
            }
        }
    }
}

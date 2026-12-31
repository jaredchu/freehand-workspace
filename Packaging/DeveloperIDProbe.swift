// Private test builds only. Compile with NativeExecutionIdentity.swift and a
// host-provided entry point with the owner-confirmed team and build marker
// compiled in. Never add this file to a shipping target. No job or key IPC.
import Foundation

// Keep the named Objective-C protocol internal: private crashed at the proxy
// cast on macOS 27.3.1. Recheck both signed and rejected calls before narrowing.
@objc(WorkspaceIdentityCheck) protocol IdentityCheck {
    func challenge(_ nonce: String, reply: @escaping (String) -> Void)
}

#if PROBE_HELPER
private final class Responder: NSObject, NSXPCListenerDelegate, IdentityCheck {
    let policy: NativeExecutionIdentity
    let marker: String

    init(_ policy: NativeExecutionIdentity, _ marker: String) {
        self.policy = policy
        self.marker = marker
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection peer: NSXPCConnection) -> Bool {
        policy.requireWorkspace(on: peer)
        peer.exportedInterface = NSXPCInterface(with: IdentityCheck.self)
        peer.exportedObject = self
        peer.invalidationHandler = { _exit(0) }
        peer.resume()
        return true
    }

    func challenge(_ nonce: String, reply: @escaping (String) -> Void) {
        guard nonce.utf8.count == 36, UUID(uuidString: nonce)?.uuidString == nonce else { return }
        reply(marker + ":" + nonce)
    }
}
#endif

enum DeveloperIDProbe {
    static func run(team: String, marker: String) -> Never {
        guard let policy = NativeExecutionIdentity(trustedTeam: team),
              UUID(uuidString: marker)?.uuidString == marker else { exit(64) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 12) { _exit(124) }
        #if PROBE_HELPER
        let handler = Responder(policy, marker)
        let listener = NSXPCListener.service()
        listener.delegate = handler
        withExtendedLifetime(handler) { listener.resume() }
        exit(70)
        #else
        let arguments = Array(CommandLine.arguments.dropFirst())
        let peer = NSXPCConnection(serviceName: NativeExecutionIdentity.Role.helper.rawValue)
        switch arguments {
        case ["--challenge"]:
            policy.requireHelper(on: peer)
        case ["--reject-reply"]:
            // Negative control: even a correctly signed helper is not Workspace.
            policy.requireWorkspace(on: peer)
        default: exit(64)
        }
        peer.remoteObjectInterface = NSXPCInterface(with: IdentityCheck.self)
        peer.resume()
        let nonce = UUID().uuidString
        let proxy = peer.remoteObjectProxyWithErrorHandler { error in
            print("transport error", (error as NSError).domain, (error as NSError).code)
            exit(2)
        }
        guard let channel = proxy as? IdentityCheck else { exit(3) }
        // The server can receive this before its reply has been authenticated.
        // Send only a disposable nonce, including in the negative control.
        channel.challenge(nonce) { value in
            guard arguments == ["--challenge"], value == marker + ":" + nonce else { exit(4) }
            print("verified challenge", marker)
            peer.invalidate()
            exit(0)
        }
        dispatchMain()
        #endif
    }
}

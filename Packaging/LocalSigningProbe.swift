// Standalone test only. Build once as an app and once with -DPROBE_HELPER as
// its embedded XPC service. Never link this into either Workspace product.
import Foundation
import Security

@objc(LocalSigningEcho) protocol LocalSigningEcho {
    func echo(_ challenge: String, reply: @escaping (String) -> Void)
}

#if PROBE_UPDATE
let probeVersion = "two"
#else
let probeVersion = "one"
#endif

struct Policy {
    let client: String
    let helper: String
    let service: String

    init?() {
        // Pinned by the trusted fixture builder before signing, not supplied by
        // an XPC message. H"…" is the certificate digest syntax of Apple's csreq.
        guard let info = Bundle.main.infoDictionary,
              let pin = info["ProbeLeaf"] as? String, pin.utf8.count == 40,
              pin.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let tag = info["ProbeFamily"] as? String, let uuid = UUID(uuidString: tag),
              tag == uuid.uuidString else { return nil }
        let app = "local.freehand.probe.p" + tag
        service = app + ".helper"
        let leaf = "certificate leaf = H\"\(pin)\""
        client = "identifier \"\(app)\" and \(leaf)"
        helper = "identifier \"\(service)\" and \(leaf)"
        guard Self.compile(client) != nil, Self.compile(helper) != nil else { return nil }
    }

    static func compile(_ text: String) -> SecRequirement? {
        var result: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &result) == errSecSuccess else { return nil }
        return result
    }

    func check(_ url: URL, requirement: String) -> OSStatus {
        var code: SecStaticCode?
        guard let rule = Self.compile(requirement),
              SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return errSecParam }
        return SecStaticCodeCheckValidity(code, [], rule)
    }
}

#if PROBE_HELPER
final class Responder: NSObject, NSXPCListenerDelegate, LocalSigningEcho {
    let policy: Policy
    init(_ policy: Policy) { self.policy = policy }
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection peer: NSXPCConnection) -> Bool {
        peer.setCodeSigningRequirement(policy.client)
        peer.exportedInterface = NSXPCInterface(with: LocalSigningEcho.self)
        peer.exportedObject = self
        peer.invalidationHandler = { exit(0) }
        peer.resume()
        return true
    }
    func echo(_ challenge: String, reply: @escaping (String) -> Void) {
        guard UUID(uuidString: challenge) != nil else { return }
        reply(probeVersion + ":" + challenge)
    }
}
#endif

@main struct LocalSigningProbe {
    static func main() {
        guard let policy = Policy() else { exit(64) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 12) { _exit(124) }
        #if PROBE_HELPER
        let handler = Responder(policy)
        let listener = NSXPCListener.service()
        listener.delegate = handler
        withExtendedLifetime(handler) { listener.resume() }
        #else
        let arguments = CommandLine.arguments.dropFirst()
        if arguments.elementsEqual(["--check"]) {
            let app = Bundle.main.bundleURL
            let nested = app.appendingPathComponent("Contents/XPCServices/" + policy.service + ".xpc")
            let client = policy.check(app, requirement: policy.client)
            let helper = policy.check(nested, requirement: policy.helper)
            print("static", probeVersion, client, helper)
            exit(client == 0 && helper == 0 ? 0 : 1)
        }
        // Deliberately exercise the transport separately, even for a negative
        // fixture. Send only a disposable challenge, never jobs or secrets.
        guard arguments.elementsEqual(["--echo"]) else { exit(64) }
        let peer = NSXPCConnection(serviceName: policy.service)
        peer.setCodeSigningRequirement(policy.helper)
        peer.remoteObjectInterface = NSXPCInterface(with: LocalSigningEcho.self)
        peer.resume()
        let challenge = UUID().uuidString
        let proxy = peer.remoteObjectProxyWithErrorHandler { error in
            print("transport error", (error as NSError).domain, (error as NSError).code)
            exit(2)
        }
        guard let echo = proxy as? LocalSigningEcho else { exit(3) }
        echo.echo(challenge) { answer in
            guard answer == probeVersion + ":" + challenge else { exit(4) }
            print("matched reply", probeVersion)
            peer.invalidate()
            exit(0)
        }
        dispatchMain()
        #endif
    }
}

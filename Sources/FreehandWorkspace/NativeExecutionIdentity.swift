import Foundation
import Security

/// A signing policy for a future service, not an approval or a running endpoint.
/// Never discover the expected team from a caller, bundle metadata or environment.
struct NativeExecutionIdentity {
    // No provisioned production team or authenticated service in this build.
    static let configured: Self? = nil

    enum Role: String {
        case workspace = "com.jaredchu.FreehandWorkspace"
        case helper = "com.jaredchu.FreehandWorkspace.ScheduleHelper"
    }
    private let client: String
    private let server: String

    init?(trustedTeam team: String) {
        guard team.utf8.count == 10, team.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }) else {
            return nil
        }
        // Developer ID intermediate and Developer ID Application leaf, not just
        // a matching identifier and OU. Rotation within the same team is possible.
        let anchor = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists " +
            "and certificate leaf[field.1.2.840.113635.100.6.1.13] exists " +
            "and certificate leaf[subject.OU] = \"\(team)\""
        func requirement(_ role: Role) -> String? {
            let text = "identifier \"\(role.rawValue)\" and \(anchor)"
            var requirement: SecRequirement?
            guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
                  requirement != nil else { return nil }
            return text
        }
        guard let client = requirement(.workspace), let server = requirement(.helper) else { return nil }
        self.client = client
        self.server = server
    }

    func accepts(_ code: SecStaticCode, as role: Role) -> Bool {
        var requirement: SecRequirement?
        let text = role == .workspace ? client : server
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    // Install requirements before handing the suspended transport to either side.
    // An embedded XPC service receives a connection rather than an endpoint.
    // Both policies authenticate incoming messages only, not outgoing requests.
    func requireWorkspace(on peer: NSXPCConnection) {
        peer.setCodeSigningRequirement(client)
    }

    func requireHelper(on peer: NSXPCConnection) {
        peer.setCodeSigningRequirement(server)
    }

    // Anonymous rehearsal only: no registered name, interface or exported object.
    func listener() -> NSXPCListener {
        let listener = NSXPCListener.anonymous()
        listener.setConnectionCodeSigningRequirement(client)
        return listener
    }

    func connection(to endpoint: NSXPCListenerEndpoint) -> NSXPCConnection {
        let connection = NSXPCConnection(listenerEndpoint: endpoint)
        requireHelper(on: connection)
        return connection
    }
}

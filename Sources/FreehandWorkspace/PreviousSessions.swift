import Foundation
import FreehandCore

/// A previous working set is an offer, never a launch plan. Titles come only from the
/// current visible catalog, and a path that now denotes another folder is not a match.
@MainActor
struct PreviousSessions {
    struct Reference: Codable, Equatable {
        let id: String
        let cwd: String
        let device: Int64
        let inode: UInt64

        var identity: FolderIdentity { FolderIdentity(device: device, inode: inode) }

        init(session: LocalSession, folder: FolderIdentity) {
            id = session.id
            cwd = session.cwd
            device = folder.device
            inode = folder.inode
        }
    }

    private let home: FreehandHome
    private let defaults: UserDefaults
    private let key: String
    private(set) var references: [Reference]

    static func local() -> Self? {
        guard !CommandLine.arguments.contains("--demo"),
              let home = try? FreehandHome.resolve(environment: ProcessInfo.processInfo.environment, userHome: NSHomeDirectory()),
              let defaults = UserDefaults(suiteName: "FreehandWorkspace.PreviousSessions") else { return nil }
        return Self(home: home, defaults: defaults)
    }

    init(home: FreehandHome, defaults: UserDefaults) {
        self.home = home
        self.defaults = defaults
        key = "resume.v1:" + home.path
        let data = defaults.data(forKey: key) ?? Data()
        let decoded = (try? JSONDecoder().decode([Reference].self, from: data)) ?? []
        let grouped = Dictionary(grouping: decoded, by: \.id)
        references = decoded.filter {
            SessionID.isValid($0.id) && grouped[$0.id]?.count == 1 && $0.cwd.hasPrefix("/") &&
                !$0.cwd.split(separator: "/").contains("..") && !TextSafety.containsControlCharacters($0.cwd)
        }
    }

    /// Called after quit is accepted, with the tabs from before teardown. Never treat a
    /// new-session tab's inferred match as its identity, even after its title has synced.
    mutating func remember(_ tabs: [EmbeddedTerminal]) {
        let saved = tabs.compactMap { tab -> Reference? in
            guard tab.state == .running, case .resume(let target, let plan) = tab.launch,
                  let identity = tab.resumedFolder, plan.freehandHome.utf8.elementsEqual(home.path.utf8),
                  target.home.path.utf8.elementsEqual(home.path.utf8), plan.sessionID == target.session.id,
                  plan.cwd.utf8.elementsEqual(target.session.cwd.utf8),
                  target.session.directory.utf8.elementsEqual(home.sessionDirectory(plan.sessionID).utf8)
            else { return nil }
            return Reference(session: target.session, folder: identity)
        }
        guard !saved.isEmpty, let data = try? JSONEncoder().encode(saved) else { dismiss(); return }
        defaults.set(data, forKey: key)
        references = saved
    }

    mutating func dismiss() {
        defaults.removeObject(forKey: key)
        references = []
    }

    /// Fail closed during catalog/config reads, including a failed config read at startup.
    /// Search is not a visibility policy; hidden projects and unavailable folders are.
    func offered(in store: SessionStore, excluding openIDs: Set<String>) -> [LocalSession] {
        guard !references.isEmpty, store.configured, store.phase == .ready, !store.settingsBusy,
              store.configWarning == nil, store.home?.path.utf8.elementsEqual(home.path.utf8) == true else { return [] }
        let pending = Set(references.map(\.id)).subtracting(openIDs)
        guard !pending.isEmpty else { return [] }
        let sessions = Dictionary(grouping: store.sessions.lazy.filter { pending.contains($0.id) }, by: \.id)
        return references.compactMap { ref in
            guard !openIDs.contains(ref.id), let matches = sessions[ref.id], matches.count == 1,
                  let session = matches.first, session.cwd.utf8.elementsEqual(ref.cwd.utf8),
                  session.directory.utf8.elementsEqual(home.sessionDirectory(ref.id).utf8),
                  store.info(session.cwd).identity == ref.identity, !store.isHidden(session) else { return nil }
            return session
        }
    }
}

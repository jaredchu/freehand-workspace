import SwiftUI
import FreehandCore

/// A one-shot CLI process. Never start the workspace delegate, terminal or legacy reader.
@MainActor
final class ScheduleApprovalApp: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let request: NativeScheduleCLI.Request
    private var window: NSWindow?
    private var publishing = false

    init(_ request: NativeScheduleCLI.Request) { self.request = request }

    static func run(_ request: NativeScheduleCLI.Request) -> Never {
        // Positional CLI arguments must not enter AppKit's open-document handling.
        UserDefaults.standard.register(defaults: ["NSTreatUnknownArgumentsAsOpen": false])
        let app = NSApplication.shared
        let delegate = ScheduleApprovalApp(request)
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
        delegate.cancel()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let mainMenu = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        mainMenu.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = appMenu
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        mainMenu.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = edit
        NSApp.mainMenu = mainMenu
        let content = ScheduleApproval(request: request, onPublication: { [weak self] in self?.publishing = $0 },
                                       finish: { NativeScheduleCLI.finish($0) })
        let window = NSWindow(contentViewController: NSHostingController(rootView: content))
        self.window = window
        window.styleMask = [.titled, .closable]
        window.setContentSize(NSSize(width: 650, height: 600))
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.title = "Freehand · Schedule request"
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func cancel() -> Never {
        NativeScheduleCLI.finish(.failure(publishing ? .uncertain : .cancelled))
    }

    func windowWillClose(_ notification: Notification) { cancel() }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply { cancel() }
}

struct ScheduleApproval: View {
    typealias CLI = NativeScheduleCLI
    let request: CLI.Request
    let onPublication: (Bool) -> Void
    let finish: (Result<Data, CLI.Issue>) -> Void
    var keys: any NativeDraftKeys = NativeDraftKeychain()
    @StateObject private var catalog = SessionStore()
    @State private var password = ""
    @State private var legacy = false
    @State private var problem: CLI.Issue?
    @State private var busy = false
    @State private var pending: Pending?

    private struct Pending {
        let library: NativeDraftStore
        let decision: CLI.Decision
    }

    private var heading: String {
        switch request {
        case .create: return "New disabled draft"
        case .update: return "Replace disabled draft"
        case .list: return "Share all draft summaries?"
        case .inspect: return "Share draft summary?"
        case .preview: return "Preview"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(heading, systemImage: "lock").font(.title2.bold())
            Text("CLI request · Only continue if you requested this. No job can run.")
            Text(verbatim: TextSafety.singleLine(catalog.home?.path ?? "Home unavailable"))
                .font(.caption.monospaced()).fixedSize(horizontal: false, vertical: true)
            Divider()
            if let pending {
                switch pending.decision {
                case .save(let review, let previous):
                    if let previous {
                        Text(verbatim: "Replaces \(previous.plan.name) · r\(previous.revision) · \(previous.plan.project)")
                            .foregroundStyle(.orange)
                    }
                    NativePlanSummary(review: review)
                case .share(let items):
                    List(items, id: \.id) { item in
                        VStack(alignment: .leading) {
                            Text(verbatim: "\(item.name) · \(item.kind) · Disabled")
                            Text(verbatim: "\(item.id.uuidString) · r\(item.revision) · \(item.cadence)").font(.caption)
                        }
                    }.overlay { if items.isEmpty { Text("No drafts") } }
                }
                Text("Returns name, ID, revision, type, cadence and disabled status to the caller.").foregroundStyle(.secondary)
            } else {
                Spacer()
                if let problem {
                    Text(problem == .keyUnavailable ? NativeDraftAccess.keyMessage :
                        "Cannot review this request (\(problem.rawValue)). Check the project and library, then try again.")
                } else if legacy {
                    Text("This library uses its original passphrase. Unlocking does not approve the request.")
                    SecureField("Library passphrase", text: $password)
                } else if busy || creating {
                    Text("Preparing local review…")
                } else {
                    Text("Review locally. Nothing is shared or saved until you confirm.")
                }
                Spacer()
            }
            Divider()
            HStack {
                if busy { ProgressView().controlSize(.small) }
                // Keep the review and approval targets separate even on a double click.
                if pending == nil && problem == nil {
                    if legacy {
                        Button("Unlock to review", action: unlock)
                            .disabled(password.count < 12 || password.utf8.count > 1024)
                    } else if !creating {
                        Button("Review request", action: unlock)
                    }
                }
                Spacer()
                if let pending {
                    Button(request.writes ? "Save disabled draft" : "Share summaries") { approve(pending) }
                        .buttonStyle(.borderedProminent)
                }
                Button(problem == nil ? "Cancel" : "Close") { finish(.failure(problem ?? .cancelled)) }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20).frame(width: 650, height: 600).disabled(busy).textFieldStyle(.roundedBorder)
        .onAppear { if creating && !legacy && pending == nil && problem == nil { unlock() } }
    }

    private var creating: Bool {
        if case .create = request { return true }
        return false
    }

    private func unlock() {
        guard !busy else { return }
        guard let home = catalog.home?.path, !TextSafety.containsControlCharacters(home) else {
            finish(.failure(.unavailable)); return
        }
        let secret = password, manual = legacy, allowNew = creating, keys = keys
        password = ""; busy = true
        Task { @MainActor in
            do {
                let library = try await Task.detached {
                    if manual { return try NativeDraftStore.openLibrary(home: home, password: secret, create: false) }
                    return try NativeDraftStore.automatic(home: home, allowNew: allowNew, keys: keys)
                }.value
                let projects = try await projectSnapshot()
                let decision = try CLI.prepare(request, in: library, projects: projects, now: Date())
                pending = Pending(library: library, decision: decision)
            } catch NativeDraftAccess.passphraseRequired {
                legacy = true
            } catch {
                problem = CLI.issue(for: error)
            }
            busy = false
        }
    }

    private func projectSnapshot() async throws -> [String] {
        guard request.writes else { return [] }
        catalog.refresh()
        for await phase in catalog.$phase.values where phase != .loading {
            guard phase == .ready, catalog.configWarning == nil else { throw CLI.Issue.invalidProject }
            return catalog.projects(matching: "").filter { !$0.missing && catalog.info($0.folder).identity != nil }.map(\.folder)
        }
        throw CLI.Issue.invalidProject
    }

    private func approve(_ pending: Pending) {
        guard !busy else { return }
        busy = true
        onPublication(request.writes)
        Task { @MainActor in
            do {
                let data = try await Task.detached { try pending.decision.approve(in: pending.library) }.value
                finish(.success(data))
            } catch NativeDraftAccess.keyUnavailable {
                onPublication(false)
                self.pending = nil
                problem = .keyUnavailable
                busy = false
            } catch { finish(.failure(CLI.issue(for: error))) }
        }
    }
}

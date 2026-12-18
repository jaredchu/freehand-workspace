import AppKit
import FreehandCore
import SwiftUI

struct ProjectSplit {
    static let divider: CGFloat = 7
    static func width(available: CGFloat, requested: CGFloat?) -> CGFloat? {
        let maximum = available - 420 - divider
        guard maximum >= 320 else { return nil }
        return min(maximum, max(320, requested ?? (available * 0.4).rounded()))
    }
}

/// Hosts existing views, never processes. Pinned history stays mounted underneath the
/// shell so temporarily using the right column for commands doesn't reset its scroll.
struct SessionTerminalDetail: View {
    let entry: EmbeddedTerminal
    @ObservedObject var controller: ResumeController
    @ObservedObject var store: SessionStore
    let pin: PinnedHistory?
    let pinnedSession: LocalSession?
    let unpin: () -> Void
    /// Shows this conversation's History (Freehand keeps running), or nil when there is none to show.
    let showHistory: (() -> Void)?
    @State private var requestedWidth: CGFloat?
    @GestureState private var translation: CGFloat = 0
    @State private var shellFocused = false

    private struct FocusTarget: Equatable {
        let owner: UInt64
        let shell: UInt64?
        let compact: Bool
        let requested: Bool
        let running: Bool
    }

    /// The terminal the deferred focus step may give the keyboard. A pending explicit request for this shell that it can
    /// no longer take (stopping or ended) moves nothing: a shell choice is never redirected to the Freehand prompt.
    static func focusTarget(freehand: WorkspaceTerminalView, shell: ProjectShell?, toShell: Bool,
                            pendingRequest: UInt64?) -> WorkspaceTerminalView? {
        if toShell, let shell { return shell.view }
        if let shell, pendingRequest == shell.id { return nil }
        return freehand
    }

    private var shell: ProjectShell? { controller.shell(for: entry) }
    private var allowed: Bool { store.permitsShell(entry) }
    private var requested: Bool { shell.map { controller.shellInput == $0.id } ?? false }
    // Activity may explicitly show an existing shell even when the project is no longer listed.
    // Never offer a launch, restart or start path there.
    private var visible: Bool {
        guard let shell, shell.visible else { return false }
        return allowed ? (requested || !compactWidth) : requested && shell.live
    }
    @State private var compactWidth = false
    private var hasPin: Bool { pinnedSession != nil && pin != nil }

    private func toggle() {
        guard controller.canSwitch else { return }
        if visible {
            controller.showShell(entry, visible: false)
        } else if allowed {
            controller.openShell(entry, store: store)
        }
    }

    private var toggleButton: some View {
        HStack(spacing: 4) {
            if controller.shellCheck != nil {
                ProgressView().controlSize(.small)
            } else if allowed && (entry.state == .running || shell != nil) {
                // Hidden projects never offer the button; a shell already running there stays reachable from Activity.
                Button(action: toggle) {
                    Label("Project Terminal", systemImage: visible ? "terminal.fill" : "terminal")
                }
                .labelStyle(HeaderToolIcon())
                .buttonStyle(.accessoryBar)
                .fixedSize()
                .disabled(shell == nil && !store.canLaunchShell)
                .tint(visible ? Color.accentColor : nil)
                .help(visible ? "Hide Project Terminal (⌃`)" : "Project Terminal (⌃`) · Start: \(TextSafety.singleLine(entry.cwd))")
                .accessibilityLabel(visible ? "Hide Project Terminal" : "Show Project Terminal")
            } else if let shell, shell.live {
                Button("End Terminal…") { controller.requestShellStop(shell.id) }
            }
        }.disabled(!controller.canSwitch)
    }

    var body: some View {
        GeometryReader { geometry in
            let available = geometry.size.width
            let base = ProjectSplit.width(available: available, requested: requestedWidth)
            let width = ProjectSplit.width(available: available, requested: base.map { $0 - translation })
            let pinWidth = PinnedHistory.width(available: available)
            let compact = visible && width == nil
            let beside = visible ? width : (hasPin ? pinWidth : nil)
            HStack(spacing: 0) {
                if !compact {
                    VStack(spacing: 0) {
                        if hasPin && pinWidth == nil {
                            HStack {
                                Label("Widen to show pinned history", systemImage: "pin.fill").lineLimit(1)
                                Spacer()
                                Button("Unpin", action: unpin)
                            }.font(WorkspaceType.detail).padding(.horizontal, 10).padding(.top, 6)
                        }
                        TerminalPane(controller: controller, entry: entry, controls: toggleButton, showHistory: showHistory,
                                     showPaths: allowed)
                        .overlay(alignment: .top) {
                            if visible && !shellFocused { Color.accentColor.frame(height: 2) }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if let base, visible {
                    divider(available: available, base: base)
                } else if beside != nil { Divider() }
                if compact || beside != nil {
                    ZStack(alignment: .topTrailing) {
                        if let pin, let pinnedSession, let pinWidth {
                            PinnedHistoryPane(pin: pin, title: pinnedSession.displayTitle, close: unpin)
                                .id(pin.id).frame(width: pinWidth)
                                .opacity(visible ? 0 : 1).allowsHitTesting(!visible).accessibilityHidden(visible)
                        }
                        if visible, let shell {
                            shellPane(shell, compact: compact)
                                .overlay(alignment: .top) {
                                    if shellFocused { Color.accentColor.frame(height: 2) }
                                }
                        }
                    }
                    .frame(width: compact ? available : beside, height: geometry.size.height)
                    .clipped()
                }
            }
            .onChange(of: width == nil, initial: true) { _, narrow in compactWidth = narrow }
            // Activity and the window's own shell checks use what is on screen, not the selection alone.
            .onChange(of: ResumeController.DisplayedPanes(owner: entry.serial, freehand: !compact,
                                                          shell: visible ? shell?.id : nil), initial: true) { _, panes in
                controller.reportDisplayed(panes, owner: panes.owner)
            }
            // Focus follows an explicit command, not the existence of a right pane.
            .task(id: FocusTarget(owner: entry.serial,
                                  shell: visible ? shell?.id : nil,
                                  compact: compact, requested: requested, running: shell?.state == .running)) {
                await Task.yield()
                guard !Task.isCancelled, controller.selected?.view === entry.view else { return }
                controller.acknowledgeShownTurn()
                let toShell = visible && requested && shell?.state == .running
                let target = Self.focusTarget(freehand: entry.view, shell: shell, toShell: toShell,
                                              pendingRequest: controller.focusRequest)
                if let target, let window = target.window {
                    let current = window.firstResponder
                    // A text field (sidebar search) keeps the keyboard unless Activity or the unread jump asked for this.
                    let explicit = toShell ? shell.map { controller.claimFocus($0.id) } ?? false
                                           : controller.claimFocus(entry.serial)
                    if explicit || current is WorkspaceTerminalView || current === window || current == nil {
                        window.makeFirstResponder(target)
                    }
                }
            }
        }
        .onDisappear { controller.reportDisplayed(nil, owner: entry.serial) }
        .onReceive(controller.toggleProjectTerminal) {
            guard controller.window?.isKeyWindow == true, controller.window?.isVisible == true else { return }
            toggle()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if note.object as? NSWindow === controller.window { controller.acknowledgeShownTurn() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didUpdateNotification)) { note in
            guard let view = shell?.view, let window = note.object as? NSWindow, window === view.window else { return }
            let focused = window.firstResponder === view
            if focused != shellFocused { shellFocused = focused }
        }
    }

    private func divider(available: CGFloat, base: CGFloat) -> some View {
        Color.clear
            .frame(width: ProjectSplit.divider)
            .overlay { Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1) }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($translation) { drag, distance, _ in distance = drag.translation.width }
                .onEnded { drag in
                    requestedWidth = ProjectSplit.width(available: available, requested: base - drag.translation.width)
                })
            .onTapGesture(count: 2) { requestedWidth = nil }
            .help("Drag to resize. Double-click to reset.")
    }

    private func shellPane(_ shell: ProjectShell, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                if compact { Button("Freehand", action: toggle) }
                if hasPin && !compact {
                    Picker("Side pane", selection: Binding(get: { visible }, set: { show in
                        if !show { controller.showShell(entry, visible: false) }
                    })) {
                        Text("Terminal").tag(true)
                        Text("History").tag(false)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    .help("Return to pinned history without ending the shell")
                }
                Text((shell.executable as NSString).lastPathComponent).font(WorkspaceType.title).lineLimit(1)
                Spacer()
                if shell.live {
                    Menu {
                        Button("End Terminal…", role: .destructive) { controller.requestShellStop(shell.id) }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Project terminal actions")
                    .disabled(shell.state != .running)
                }
                Button(action: toggle) { Label("Hide terminal", systemImage: "xmark.circle.fill") }
                    .buttonStyle(.plain).labelStyle(.iconOnly).help("Hide without ending the terminal (⌃`)")
            }.disabled(!controller.canSwitch).paneHeaderRow()
            if allowed {
                Text("Start: \(TextSafety.singleLine(entry.cwd))")
                    .font(WorkspaceType.path).truncationMode(.middle).paneHeaderDetail()
            }
            if case .ended(let message) = shell.state {
                HStack {
                    Text(message).lineLimit(1)
                    Spacer()
                    Button("Restart") { controller.openShell(entry, store: store, restart: true) }
                        .disabled(!store.canLaunchShell)
                    Button("Dismiss") { controller.dismissShell(entry) }
                }.disabled(!controller.canSwitch).padding(.horizontal).padding(.bottom, 8)
            } else if shell.state == .stopping {
                Text("Stopping…").padding(.horizontal)
            }
            Divider()
            TerminalHost(view: shell.view) { controller.toggleProjectTerminal.send() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// The End Terminal… confirmation, pinned to one shell. Mounted on the detail column, so it works for a shell beside
/// Freehand, a hidden one and one whose Freehand has exited.
struct ShellStopPrompt: ViewModifier {
    @ObservedObject var resume: ResumeController

    func body(content: Content) -> some View {
        content
            .alert("End Project Terminal?", isPresented: Binding(get: { resume.shellStop != nil }, set: { if !$0 { resume.cancelShellStop() } }),
                   presenting: resume.shellStop) { request in
                Button("End Terminal", role: .destructive) { resume.confirmShellStop(request.id) }
                Button("Cancel", role: .cancel) { resume.cancelShellStop() }
            } message: { request in
                Text(Self.message(resume.shells[request.id]))
            }
    }

    static func message(_ shell: ProjectShell?) -> String {
        let name = shell.map { " in \(TextSafety.singleLine($0.projectName))" } ?? ""
        return "This stops the project terminal\(name) and can interrupt running commands. It does not stop Freehand."
    }
}

/// A project shell whose Freehand has exited, shown on its own (chosen from Activity). It can be used and ended here;
/// its conversation's History and Resume Here stay available from the sidebar meanwhile.
struct LoneShellPane: View {
    let shell: ProjectShell
    @ObservedObject var controller: ResumeController

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                ConversationHeading(project: shell.projectName, title: "Project Terminal")
                Text("· \(shell.title)").foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if shell.state == .stopping {
                    ProgressView().controlSize(.small).accessibilityLabel("Stopping project terminal")
                } else {
                    Button("End Terminal…") { controller.requestShellStop(shell.id) }
                        .help("End this shell. It can interrupt running commands.")
                }
            }
            .disabled(!controller.canSwitch).paneHeaderRow()
            Text("Freehand has exited. This terminal is still running.")
                .font(WorkspaceType.detail).paneHeaderDetail()
            Divider()
            TerminalHost(view: shell.view).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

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
    @State private var requestedWidth: CGFloat?
    @GestureState private var translation: CGFloat = 0
    @State private var shellFocused = false

    private struct FocusTarget: Equatable {
        let owner: ObjectIdentifier
        let shell: ObjectIdentifier?
        let compact: Bool
        let requested: Bool
        let running: Bool
    }

    private var shell: ProjectShell? { controller.shell(for: entry) }
    private var allowed: Bool { store.permitsShell(entry) }
    private var requested: Bool { controller.shellInput == entry.shellKey }
    private var visible: Bool { shell?.visible == true && allowed && (requested || !compactWidth) }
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
                Button(action: toggle) {
                    ViewThatFits(in: .horizontal) {
                        Label("Terminal", systemImage: "terminal").fixedSize()
                        Image(systemName: "terminal")
                    }
                }
                .disabled(shell == nil && !store.canLaunchShell)
                .tint(visible ? Color.accentColor : nil)
                .help(visible ? "Hide Project Terminal (⌥⌘T)" : "Project Terminal (⌥⌘T) · Start: \(TextSafety.singleLine(entry.cwd))")
                .accessibilityLabel(visible ? "Hide Project Terminal" : "Show Project Terminal")
            } else if shell?.live == true {
                Button("End Terminal…") { controller.requestShellStop(entry) }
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
                            }.font(.caption).padding(.horizontal, 10).padding(.top, 6)
                        }
                        TerminalPane(controller: controller, entry: entry, controls: toggleButton) {
                            controller.close(entry.id)
                            store.refresh()
                        }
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
            // Focus follows an explicit command, not the existence of a right pane.
            .task(id: FocusTarget(owner: entry.shellKey,
                                  shell: visible ? shell.map { ObjectIdentifier($0.view) } : nil,
                                  compact: compact, requested: requested, running: shell?.state == .running)) {
                await Task.yield()
                guard !Task.isCancelled, controller.selected?.view === entry.view else { return }
                controller.acknowledgeShownTurn()
                let target = visible && requested && shell?.state == .running ? shell?.view : entry.view
                if let target, let window = target.window {
                    let current = window.firstResponder
                    if current is WorkspaceTerminalView || current === window || current == nil {
                        window.makeFirstResponder(target)
                    }
                }
            }
        }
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
                Text((shell.executable as NSString).lastPathComponent).lineLimit(1)
                Spacer()
                if shell.live {
                    Menu {
                        Button("End Terminal…", role: .destructive) { controller.requestShellStop(entry) }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Project terminal actions")
                    .disabled(shell.state != .running)
                }
                Button(action: toggle) { Label("Hide terminal", systemImage: "xmark.circle.fill") }
                    .buttonStyle(.plain).labelStyle(.iconOnly).help("Hide without ending the terminal (⌥⌘T)")
            }.disabled(!controller.canSwitch).padding([.top, .horizontal])
            Text("Start: \(TextSafety.singleLine(entry.cwd))")
                .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                .padding(.horizontal).padding(.bottom, 8)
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
            TerminalHost(view: shell.view).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct ShellStopPrompt: ViewModifier {
    @ObservedObject var resume: ResumeController

    func body(content: Content) -> some View {
        content
            .alert("End Project Terminal?", isPresented: Binding(get: { resume.shellStop != nil }, set: { if !$0 { resume.cancelShellStop() } }),
                   presenting: resume.shellStop) { request in
                Button(request.closingTab ? "End Terminal and Close Tab" : "End Terminal", role: .destructive) {
                    resume.confirmShellStop(request.id)
                }
                Button("Cancel", role: .cancel) { resume.cancelShellStop() }
            } message: { _ in
                Text("This stops the shell and can interrupt running commands. It does not stop Freehand.")
            }
    }
}

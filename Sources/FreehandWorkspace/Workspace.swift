import SwiftUI

// The demo can open a deep history without allocating a transcript.
struct Conversation: Identifiable, Hashable {
    let project: String
    let title: String
    let turns: Int
    var id: String { project + "/" + title }

    static let examples = [
        Conversation(project: "Harbor", title: "Trace the preview delay", turns: 10_000),
        Conversation(project: "Harbor", title: "Fix the preview delay", turns: 42),
        Conversation(project: "Orchard", title: "Trace the preview delay", turns: 13),
        Conversation(project: "Orchard", title: "Check the release build", turns: 1)
    ]

    func reply(at turn: Int) -> String {
        if turns == 10_000 && turn == 9_980 {
            return "The image cache missed. Reuse thumbnails between previews."
        }
        return "\(project) · Preview ready in \(80 + turn % 17) ms. All checks passed."
    }
}

struct History: View {
    let session: Conversation
    @State private var page = 0
    private let size = 20
    private var last: Int { session.turns - page * size }
    private var first: Int { max(1, last - size + 1) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(session.project, systemImage: "folder")
                Text("/").foregroundStyle(.tertiary)
                Text(session.title).fontWeight(.semibold)
                Spacer()
                Text("SAMPLE DATA").font(.caption2.bold()).foregroundStyle(.orange)
            }.padding()
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(first...last, id: \.self) { turn in
                        VStack(alignment: .leading, spacing: 5) {
                            Text("#\(turn)  ›  Run preview check").foregroundStyle(.mint)
                            Text(session.reply(at: turn))
                        }
                    }
                }
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .defaultScrollAnchor(.bottom)
            .id(page)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(white: 0.08))
            .environment(\.colorScheme, .dark)
            Divider()
            HStack {
                Button("Older") { page += 1 }.disabled(first == 1).keyboardShortcut("[")
                Button("Newer") { page -= 1 }.disabled(page == 0).keyboardShortcut("]")
                Spacer()
                Text("\(first)–\(last) of \(session.turns) turns").monospacedDigit()
                Button("Latest") { page = 0 }.disabled(page == 0).keyboardShortcut("l")
            }.padding()
        }
    }
}

/// A nonselectable row keeps project actions out of macOS's hover-only section header.
struct ProjectSection<Header: View, Content: View>: View {
    let name: String
    let count: Int
    let query: String
    @ViewBuilder let content: (Int) -> Content
    @ViewBuilder let header: () -> Header
    @State private var isExpanded = true
    @State private var page = 1
    private let pageSize = 5

    var body: some View {
        HStack(spacing: 4) {
            header()
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
            Button { isExpanded.toggle() } label: {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.forward")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.primary)
                    .frame(width: 22, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isExpanded ? "Collapse \(name)" : "Expand \(name)")
            .help(isExpanded ? "Collapse project" : "Expand project")
        }
        .padding(.top, 4)
        .selectionDisabled()
        .onChange(of: query) {
            page = 1
            if !query.isEmpty { isExpanded = true }
        }

        if isExpanded {
            let limit = page * pageSize
            content(limit)
            if count > pageSize {
                HStack(spacing: 12) {
                    if count > limit {
                        Button("Show more (\(count - limit))") { page += 1 }
                    }
                    if page > 1 {
                        Button("Show less") { page = 1 }
                    }
                }
                .font(.caption)
                .buttonStyle(.borderless)
                .selectionDisabled()
            }
        }
    }
}

struct Workspace: View {
    @State private var selected: Conversation? = Conversation.examples.first
    @State private var query = ""

    var body: some View {
        NavigationSplitView {
            List(selection: $selected) {
                ForEach(["Harbor", "Orchard"], id: \.self) { project in
                    let matches = Conversation.examples.filter {
                        $0.project == project && (query.isEmpty || $0.id.localizedCaseInsensitiveContains(query))
                    }
                    if !matches.isEmpty {
                        ProjectSection(name: project, count: matches.count, query: query) { limit in
                            ForEach(matches.prefix(limit)) { session in
                                VStack(alignment: .leading) {
                                    Text(session.title)
                                    Text("\(session.turns) turns").font(.caption).foregroundStyle(.secondary)
                                }.padding(.vertical, 3).tag(session)
                            }
                        } header: {
                            Text(project)
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: "Project or title")
            .navigationSplitViewColumnWidth(min: 210, ideal: 255)
        } detail: {
            if let selected {
                History(session: selected).id(selected.id)
            } else {
                ContentUnavailableView("Select a conversation", systemImage: "terminal")
            }
        }
        .frame(minWidth: 760, minHeight: 440)
    }
}

@main
struct FreehandWorkspace: App {
    // `--demo` shows the generated sample sessions; otherwise local Freehand sessions are read.
    private let demo = CommandLine.arguments.dropFirst().contains("--demo")
    // Holds ⌘Q (and closing the last window) while an embedded Freehand is running.
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window(demo ? "Freehand Workspace — Sample Data" : "Freehand Workspace", id: "workspace") {
            Group {
                if demo { Workspace() } else { LocalWorkspace() }
            }.onAppear {
                NSApp.setActivationPolicy(.regular)
                NSApp.activate(ignoringOtherApps: true)
            }
        }.defaultSize(width: 1020, height: 680)
    }
}

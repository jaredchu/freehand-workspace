import SwiftUI

/// Only reachable from the sample workspace. Playback advances an in-memory clock.
struct ScheduleDemoView: View {
    @Binding var demo: ScheduleDemo
    @Binding var query: String

    @State private var showingHistory = false
    @State private var route: ScheduleDraftView.Route?
    let drafts: ScheduleDraftBook
    var prepare: ScheduleDemo.Prepare = { ScheduleDemo.SampleSession($0) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(demo.project.map { "\($0) schedules" } ?? "Schedules", systemImage: "calendar.badge.clock")
                    .font(WorkspaceType.title)
                Spacer()
                if demo.source == .sample {
                    Button("Run history…", systemImage: "clock.arrow.circlepath") {
                        showingHistory = true
                    }.help("Separate native service sample · No job will run")
                }
                Picker("Simulated source", selection: Binding(get: { demo.source }, set: { demo.simulate($0) })) {
                    ForEach(ScheduleDemo.Source.allCases, id: \.self) { source in Text(source.rawValue) }
                }
                .labelsHidden().fixedSize()
            }
            .paneHeaderRow(singleLine: true)
            Divider()
            if demo.source == .sample {
                HStack {
                    if drafts.locked {
                        Button("Open draft library…", systemImage: "lock") { open(nil) }
                    } else {
                        if drafts.persistent { Button("Lock", systemImage: "lock") { drafts.lock() } }
                        Button("New schedule…", systemImage: "plus") { open(drafts.new(project: demo.project)) }
                        Button("Drafts (\(drafts.drafts.count))") { open(nil) }
                        Spacer()
                        if let job = demo.selected, let sample = ScheduleDraft.sample(job) {
                            Button("Edit as draft…") { open(drafts.edit(sample)) }
                        }
                    }
                }.padding(.horizontal, 12).padding(.top, 8)
                playback
                Divider()
                if let job = demo.selected {
                    ScheduleInspection(job: job, demo: $demo, prepare: prepare).id(job.id)
                } else if demo.filter == .all && query.isEmpty {
                    ScheduleDashboard(summary: ScheduleOverview(demo: demo)) { demo.selection = $0 }
                } else {
                    ContentUnavailableView("No schedule selected", systemImage: "calendar",
                        description: Text("Choose another filter or select a schedule."))
                }
            } else {
                ContentUnavailableView(demo.source.rawValue, systemImage: "exclamationmark.triangle",
                    description: Text("Schedule count and activity unknown. Choose Sample data to return to the demo."))
            }
        }
        .sheet(isPresented: $showingHistory) { NativeRunMonitor(snapshot: .example) }
        .sheet(item: $route) { route in
            ScheduleDraftView(book: drafts, project: demo.project,
                              now: ScheduleDraft.demoDate.addingTimeInterval(Double(demo.second)), route: route)
        }
    }

    private func open(_ editor: ScheduleDraftBook.Editor?) {
        demo.playing = false
        demo.cancelReview()
        route = ScheduleDraftView.Route(editor: editor)
    }

    private var playback: some View {
        HStack(spacing: 8) {
            if demo.selection != nil || demo.filter != .all || !query.isEmpty {
                Button("Overview", systemImage: "chevron.left") { query = ""; demo.overview() }
            }
            Text(demo.clock).font(WorkspaceType.count).help("12 May · ICT")
            Toggle("Play in Projects", isOn: $demo.background)
            Spacer(minLength: 0)
            Button { demo.playing.toggle() } label: {
                Label(demo.playing ? "Pause demo" : "Play demo", systemImage: demo.playing ? "pause.fill" : "play.fill")
            }
            .disabled(demo.finished)
            Button { demo.advance() } label: { Label("Step one second", systemImage: "forward.frame") }
                .labelStyle(.iconOnly).help("Step one second").disabled(demo.playing || demo.finished)
            Button { demo.reset() } label: { Label("Reset demo", systemImage: "arrow.counterclockwise") }
                .labelStyle(.iconOnly).help("Reset demo clock and timers").disabled(demo.changing)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

extension ScheduleDemo {
    func rows(matching query: String) -> [Job] {
        rows.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)
            || $0.projectName.localizedCaseInsensitiveContains(query) }
    }
}

struct ScheduleDemoSidebar: View {
    @Binding var demo: ScheduleDemo
    let query: String

    var body: some View {
        VStack(spacing: 0) {
            Picker("Project", selection: Binding(get: { demo.project }, set: {
                demo = ScheduleDemo(project: $0)
            })) {
                Text("All projects").tag(String?.none)
                ForEach(["Harbor", "Orchard"], id: \.self) { Text($0).tag(Optional($0)) }
            }
            .disabled(demo.changing)
            .padding(.horizontal, 12).padding(.bottom, 6)
            if demo.source == .sample {
                filters.pickerStyle(.menu).padding(.horizontal, 12).padding(.bottom, 8)
                Divider()
                inventory
            } else {
                Text(demo.source.rawValue).foregroundStyle(.secondary).padding()
                Spacer()
            }
        }
    }

    private var filters: some View {
        let jobs = demo.jobs
        return Picker("Filter schedules", selection: Binding(get: { demo.filter }, set: { demo.choose($0) })) {
            ForEach(ScheduleDemo.Filter.allCases, id: \.self) { filter in
                Text("\(filter.rawValue) (\(jobs.filter(filter.includes).count))")
            }
        }.labelsHidden()
    }

    private var inventory: some View {
        let rows = demo.rows(matching: query)
        let selection = Binding(get: { demo.selection }, set: { if let id = $0 { demo.selection = id } })
        return List(rows, selection: selection) { job in
            VStack(alignment: .leading, spacing: 3) {
                Text(job.name).font(.headline)
                Text("\(job.projectName) · \(job.kind)").foregroundStyle(.secondary)
                ViewThatFits(in: .horizontal) {
                    HStack {
                        statusLabel(job.status).fixedSize()
                        Spacer(minLength: 2)
                        Text(job.cadence).monospacedDigit().fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        statusLabel(job.status)
                        Text(job.cadence).monospacedDigit()
                    }
                }
                if job.timer != .active {
                    let icon = job.timer == .pending ? "hourglass" : "exclamationmark.circle"
                    Label(job.timerLabel, systemImage: job.timer == .paused ? "pause.circle" : icon)
                }
                if job.drift { Label("Configuration drift", systemImage: "exclamationmark.triangle") }
                if !demo.filter.includes(job) { Text("Selected · outside filter").italic() }
            }
            .font(.callout).padding(.vertical, 4)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(job.summary + (demo.filter.includes(job) ? "" : ", outside filter"))
            .tag(job.id)
        }
        .listStyle(.sidebar)
        .overlay { if rows.isEmpty { Text("No matching schedules").foregroundStyle(.secondary) } }
        .accessibilityLabel("Sample schedules")
    }
}

private func statusLabel(_ status: ScheduleDemo.Status) -> some View {
    let symbol: String
    let color: Color
    switch status {
    case .running: (symbol, color) = ("waveform.path.ecg", .accentColor)
    case .succeeded: (symbol, color) = ("checkmark.circle", .green)
    case .failed: (symbol, color) = ("xmark.octagon", .red)
    case .missed: (symbol, color) = ("clock.badge.exclamationmark", .orange)
    case .noAttempt: (symbol, color) = ("minus.circle", .secondary)
    case .uncertain: (symbol, color) = ("questionmark.circle", .orange)
    case .interrupted: (symbol, color) = ("stop.circle", .orange)
    }
    return Label { Text(status.rawValue) } icon: { Image(systemName: symbol).foregroundStyle(color) }
}

private struct ScheduleInspection: View {
    let job: ScheduleDemo.Job
    @Binding var demo: ScheduleDemo
    let prepare: ScheduleDemo.Prepare
    @State private var history = false
    @State private var showExample = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(job.name).font(.title2.bold())
                HStack {
                    statusLabel(job.status).font(.headline)
                    if job.status == .running { Text("\(demo.second)s elapsed").monospacedDigit() }
                }
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                    fact("Project", job.projectName + " · " + job.kind)
                    fact("Timer", job.timer.rawValue)
                    fact("Configuration", job.drift ? "Drift · mismatch" : "Matches")
                    fact("Schedule", job.cadence)
                    fact("Next nominal", job.next)
                }
                .font(.callout)
                timerControls
                Divider()
                if !job.events.isEmpty {
                    Text(job.hasAttempt ? "Run timeline" : "Slot history").font(.headline)
                    ForEach(job.events, id: \.time) { event in
                        let last = job.events.last?.time == event.time
                        let issue = last && job.status.needsAttention
                        RunMilestone(time: event.time, title: event.title, detail: event.detail,
                                     color: issue ? .orange : .accentColor,
                                     symbol: issue ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                    }
                }
                Text(job.explanation).padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                if let previous = job.previous { Text("Previous run · \(previous)").font(.callout) }
                Divider()
                example
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
    }

    private func fact(_ name: String, _ value: String) -> some View {
        GridRow {
            Text(name).foregroundStyle(.secondary)
            Text(value)
        }.accessibilityElement(children: .combine)
    }

    private var timerControls: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label("Timer · demo only", systemImage: "clock").font(.headline)
            if let feedback = demo.feedback {
                HStack {
                    if job.timer == .pending { ProgressView().controlSize(.small) }
                    Text(feedback).fontWeight(.medium)
                }
            }
            if let reason = demo.blocker(for: job) {
                Text(reason).foregroundStyle(.secondary)
                if demo.canCheck {
                    Button("Check timer state") {
                        guard let check = demo.startCheck(for: job.id) else { return }
                        Task { @MainActor in
                            let state = await check.session.read()
                            demo.finishCheck(check, state: state)
                        }
                    }
                }
            } else if let review = demo.review, review.jobID == job.id {
                TimerReview(job: job, review: review, demo: $demo, prepare: prepare).id(review.id)
            } else {
                Button("\(job.action.rawValue) timer…") { demo.beginReview(for: job.id) }
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }

    private var example: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Ask Freehand · example only", systemImage: "sparkles").font(.headline)
            if job.hasAttempt {
                Picker("Question scope", selection: $history) {
                    Text("Run").tag(false)
                    Text("Schedule").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden()
                .onChange(of: history) { showExample = false }
            }
            let compare = history || !job.hasAttempt
            DisclosureGroup(compare ? "What changed since the last run?" : "What happened in this run?",
                            isExpanded: $showExample) {
                VStack(alignment: .leading, spacing: 6) {
                    if compare { Text(job.previous ?? "No previous attempt available for comparison.") }
                    Text(job.explanation)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text("Fictional data. No AI request.").font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct TimerReview: View {
    let job: ScheduleDemo.Job
    let review: ScheduleDemo.Review
    @Binding var demo: ScheduleDemo
    let prepare: ScheduleDemo.Prepare
    @State private var session: (any ScheduleDemo.Session)?
    @State private var failed = false
    @State private var scenario = ScheduleDemo.Scenario.normal

    private var scenarios: some View {
        Picker("Simulate", selection: $scenario) {
            ForEach(ScheduleDemo.Scenario.allCases, id: \.self) { Text($0.rawValue) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(review.action.rawValue) \(job.name)?").fontWeight(.semibold)
            Text("\(job.timer.rawValue) → \(review.action.target.rawValue)")
            if review.action == .pause {
                Text("Suppress future slots, starting with \(job.next). This does not stop a run.")
            } else {
                Text("Next nominal: \(job.nextSlot). A real timer may start work on load or catch up immediately.")
            }
            Text("No job runs here. Review expires after 60 seconds.").foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                scenarios.pickerStyle(.segmented).labelsHidden().fixedSize()
                scenarios.pickerStyle(.menu)
            }
            if failed {
                Text("Cannot verify this sample. Cancel and review again.").foregroundStyle(.secondary)
            } else if session == nil {
                ProgressView("Preparing review…").controlSize(.small)
            }
            HStack {
                Button("Cancel") { if demo.review?.id == review.id { demo.cancelReview() } }
                Button("Confirm \(review.action.rawValue)") {
                    guard let session, let request = demo.start(session) else { return }
                    Task { @MainActor [scenario] in
                        let reply = await session.apply(scenario)
                        demo.finish(request, session: session, reply: reply)
                    }
                }
                .disabled(session == nil)
                .buttonStyle(.borderedProminent)
            }
        }
        .task(id: review.id) {
            do {
                let prepared = try await prepare(review)
                guard !Task.isCancelled, demo.review?.id == review.id else { return }
                if prepared.id == review.id { session = prepared } else { failed = true }
            } catch { failed = true }
        }
        .task(id: review.id) {
            do { try await Task.sleep(until: review.deadline, clock: .continuous) } catch { return }
            demo.expireReview(review.id)
        }
    }
}

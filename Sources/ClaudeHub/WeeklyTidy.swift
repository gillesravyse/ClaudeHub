import AppKit
import Combine
import UserNotifications

/// Keeps the sidebar from silting up: once a week, a Claude reads a short
/// digest of every conversation that has gone quiet and sorts it into done or
/// still open.
///
/// Done ones are hidden — not deleted; Show Hidden brings them back, and
/// putting them in the Trash is a separate, confirmed step. What is still open
/// is gathered per project, ready to start a session with. Nothing is sent to
/// a session and nothing is deleted on its own.
///
/// The reading happens locally; only the digests (title, first question, last
/// few messages) go to Claude, through the `claude` CLI on the account in use,
/// with no tools, no MCP servers, no hooks and no transcript of its own.
final class WeeklyTidy: ObservableObject {
    static let shared = WeeklyTidy()

    @Published var enabled: Bool {
        didSet { defaults.set(enabled, forKey: Keys.enabled) }
    }
    @Published private(set) var running = false
    @Published private(set) var progress: String?
    @Published private(set) var report: Report?
    @Published private(set) var problem: String?

    struct Report: Codable {
        var date: Date
        var projects: [ProjectResult]
        var reviewed: Int
        var costUSD: Double
        var hiddenCount: Int { projects.reduce(0) { $0 + $1.done.count } }
        var openCount: Int { projects.reduce(0) { $0 + $1.open.count } }
    }

    struct ProjectResult: Codable, Identifiable {
        var id: String { path }
        let path: String
        let name: String
        var summary: String
        var open: [OpenSession]
        var done: [DoneSession]
    }

    struct OpenSession: Codable, Identifiable {
        let id: String
        let title: String
        let items: [String]
    }

    struct DoneSession: Codable, Identifiable {
        let id: String
        let title: String
    }

    /// Quiet for this long before a conversation is looked at: one you
    /// touched this week is not one to judge yet.
    static let quietFor: TimeInterval = 3 * 86_400
    /// Sessions per request, so one call stays a few thousand tokens.
    private static let batch = 30

    private let defaults = UserDefaults.standard
    private enum Keys {
        static let enabled = "weeklyTidyEnabled"
        static let lastRun = "weeklyTidyLastRun"
        static let reviewed = "weeklyTidyReviewed"
    }
    private weak var store: SessionStore?
    private weak var tabs: TabsModel?
    private var timer: Timer?
    /// The last activity each conversation had when it was judged, so it is
    /// judged again only once something new happened in it.
    private var reviewed: [String: Double]
    private let queue = DispatchQueue(label: "ClaudeHub.WeeklyTidy")

    private init() {
        enabled = defaults.bool(forKey: Keys.enabled)
        reviewed = defaults.dictionary(forKey: Keys.reviewed) as? [String: Double] ?? [:]
        report = Self.loadReport()
    }

    func attach(store: SessionStore, tabs: TabsModel) {
        guard self.store == nil else { return }
        self.store = store
        self.tabs = tabs
        timer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            self?.runIfDue()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in self?.runIfDue() }
    }

    /// Sunday morning, or the first moment after it this app is open.
    private func runIfDue() {
        guard enabled, !running else { return }
        let last = defaults.object(forKey: Keys.lastRun) as? Date ?? .distantPast
        guard last < Self.lastSundayMorning() else { return }
        run()
    }

    static func lastSundayMorning(now: Date = Date()) -> Date {
        let calendar = Calendar.current
        var components = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: now)
        components.weekday = 1          // Sunday
        components.hour = 9
        let sunday = calendar.date(from: components) ?? now
        return sunday <= now ? sunday : calendar.date(byAdding: .day, value: -7, to: sunday) ?? sunday
    }

    // MARK: - A run

    func run() {
        guard !running, let store else { return }
        let cutoff = Date().addingTimeInterval(-Self.quietFor)
        let hidden = store.hiddenSessionIDs
        let pinned = store.pinnedSessionIDs
        let open = SessionStore.openSessionIDs
        let known = reviewed
        let work: [(ClaudeProject, [ClaudeSession])] = store.projects.compactMap { project in
            let candidates = project.sessions.filter { session in
                !session.isCursor && session.lastActivity < cutoff
                    && !hidden.contains(session.id) && !pinned.contains(session.id) && !open.contains(session.id)
                    && known[session.id] != session.lastActivity.timeIntervalSince1970
            }
            return candidates.isEmpty ? nil : (project, candidates)
        }
        running = true
        problem = nil
        progress = work.isEmpty ? nil : "Reading \(work.reduce(0) { $0 + $1.1.count }) conversations…"
        let claude = TerminalManager.shared.claudePath
        let token = TokenStore.activeProfile.flatMap { TokenStore.cachedToken(for: $0) }

        queue.async {
            var results: [ProjectResult] = []
            var judged: [String: Double] = [:]
            var cost = 0.0
            var failures: [String] = []
            for (index, (project, sessions)) in work.enumerated() {
                DispatchQueue.main.async {
                    self.progress = "Reviewing \(project.name) (\(index + 1) of \(work.count))…"
                }
                var result = ProjectResult(path: project.path, name: project.name, summary: "", open: [], done: [])
                var summaries: [String] = []
                for start in stride(from: 0, to: sessions.count, by: Self.batch) {
                    let slice = Array(sessions[start..<min(start + Self.batch, sessions.count)])
                    switch TidyJudge.judge(project: project, sessions: slice, claude: claude, token: token) {
                    case .success(let verdicts):
                        cost += verdicts.cost
                        if !verdicts.summary.isEmpty { summaries.append(verdicts.summary) }
                        for session in slice {
                            guard let verdict = verdicts.sessions[session.id] else { continue }
                            judged[session.id] = session.lastActivity.timeIntervalSince1970
                            if verdict.done {
                                result.done.append(DoneSession(id: session.id, title: session.title))
                            } else {
                                result.open.append(OpenSession(id: session.id, title: session.title,
                                                               items: verdict.items))
                            }
                        }
                    case .failure(let error):
                        failures.append("\(project.name): \(error.message)")
                    }
                }
                result.summary = summaries.joined(separator: " ")
                if !result.done.isEmpty || !result.open.isEmpty { results.append(result) }
            }
            DispatchQueue.main.async {
                self.finish(results: results, judged: judged, cost: cost, failures: failures)
            }
        }
    }

    private func finish(results: [ProjectResult], judged: [String: Double], cost: Double, failures: [String]) {
        running = false
        progress = nil
        problem = failures.isEmpty ? nil : failures.prefix(3).joined(separator: "\n")
        defaults.set(Date(), forKey: Keys.lastRun)
        reviewed.merge(judged) { $1 }
        defaults.set(reviewed, forKey: Keys.reviewed)

        // Hidden, not deleted: reversible with one click.
        if let store {
            let byID = Dictionary(store.projects.flatMap(\.sessions).map { ($0.id, $0) }) { first, _ in first }
            for result in results {
                for done in result.done { if let session = byID[done.id] { store.setHidden(session, true) } }
            }
        }
        let report = Report(date: Date(), projects: results.sorted { $0.name < $1.name },
                            reviewed: judged.count, costUSD: cost)
        self.report = report
        Self.saveReport(report)
        announce(report)
    }

    private func announce(_ report: Report) {
        guard report.reviewed > 0 else { return }
        let projects = report.projects.filter { !$0.open.isEmpty }.count
        let body = "\(report.hiddenCount) chats hidden as done; \(report.openCount) still open"
            + (projects > 0 ? " in \(projects) project\(projects == 1 ? "" : "s")." : ".")
        let content = UNMutableNotificationContent()
        content.title = "Weekly tidy"
        content.body = body
        content.userInfo = ["weeklyTidy": true]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "weekly-tidy", content: content,
                                                                     trigger: nil))
        if RemotePush.shared.hasSubscribers {
            RemotePush.shared.send(title: "Weekly tidy", body: body, tab: nil, urgent: false)
        }
    }

    // MARK: - Acting on a report

    func showAgain(_ sessionID: String) {
        guard let store, let session = store.projects.lazy.flatMap(\.sessions).first(where: { $0.id == sessionID })
        else { return }
        store.setHidden(session, false)
        // Judged again only once something new happens in it.
        removeFromReport { project in project.done.removeAll { $0.id == sessionID } }
    }

    /// The done ones of a project to the Trash (recoverable from there).
    @discardableResult
    func trashDone(in path: String) -> Int {
        guard let store, let result = report?.projects.first(where: { $0.path == path }) else { return 0 }
        let ids = Set(result.done.map(\.id))
        let sessions = store.projects.flatMap(\.sessions).filter { ids.contains($0.id) }
        let failed = store.delete(sessions)
        tabs?.closeTabs(forSessionIDs: ids.subtracting(failed.map(\.id)))
        store.refresh()
        let failedIDs = Set(failed.map(\.id))
        removeFromReport { project in
            if project.path == path { project.done.removeAll { !failedIDs.contains($0.id) } }
        }
        return sessions.count - failed.count
    }

    /// A new session in the project with its open items typed in, not sent.
    func startSession(for path: String) {
        guard let tabs, let result = report?.projects.first(where: { $0.path == path }) else { return }
        var text = "Openstaande zaken in \(result.name), verzameld uit oudere chats:\n"
        for session in result.open {
            text += "\n\(session.title):\n"
            for item in session.items { text += "- \(item)\n" }
        }
        tabs.openNewSession(cwd: path)
        guard let tab = tabs.activeTab, tab.cwd == path else { return }
        _ = TerminalManager.shared.terminal(for: tab)
        TerminalManager.shared.typeWhenReady(text.trimmingCharacters(in: .whitespacesAndNewlines), into: tab.id)
        NSApp.activate(ignoringOtherApps: true)
    }

    func dismissOpen(in path: String) {
        removeFromReport { project in if project.path == path { project.open = [] } }
    }

    private func removeFromReport(_ change: (inout ProjectResult) -> Void) {
        guard var report else { return }
        for index in report.projects.indices { change(&report.projects[index]) }
        report.projects.removeAll { $0.open.isEmpty && $0.done.isEmpty }
        self.report = report
        Self.saveReport(report)
    }

    // MARK: - The report on disk

    /// Per app, so a Beta trying things out does not overwrite the report of
    /// the ClaudeHub in use.
    private static var reportURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ClaudeHub")
            .appendingPathComponent("weekly-tidy-\(Bundle.main.bundleIdentifier ?? "dev").json")
    }

    private static func loadReport() -> Report? {
        guard let data = try? Data(contentsOf: reportURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Report.self, from: data)
    }

    private static func saveReport(_ report: Report) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(report) else { return }
        try? FileManager.default.createDirectory(at: reportURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: reportURL)
    }
}

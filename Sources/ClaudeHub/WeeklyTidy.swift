import AppKit
import Combine
import UserNotifications

/// Keeps the sidebar from silting up: once a week, a Claude reads a short
/// digest of every conversation that has gone quiet and sorts it into done or
/// still open.
///
/// Done ones are hidden — not deleted; Show Hidden brings them back, and
/// putting them in the Trash is a separate, confirmed step. What is still open
/// is gathered per project.
///
/// A digest is only what was said, not how things are now, so what looks open
/// is often done already. Review With Claude takes that further: a session in
/// the project checks the items against the code and the tools it has, works
/// through what is left with you, and once you agree there, hands back the
/// numbers of the old chats that can go. Those go to the Trash, recoverable in
/// Finder; anything open in a tab or touched since the digest is left alone.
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

    /// Open chats handed to a review session, numbered in the order it got
    /// them, until it answers which of them can go.
    struct Review: Codable {
        let id: String
        let path: String
        let name: String
        let started: Date
        let chats: [String]
    }

    /// Reviews waiting for their answer, by id.
    @Published private(set) var reviews: [String: Review] = [:]

    /// Quiet for this long before a conversation is looked at: one you
    /// touched this week is not one to judge yet.
    static let quietFor: TimeInterval = 3 * 86_400
    /// Sessions per request, so one call stays a few thousand tokens.
    private static let batch = 30
    /// Chats per review session: enough to clear a good part of the list in
    /// one sitting, few enough to go through together.
    static let reviewBatch = 15

    private let defaults = UserDefaults.standard
    private enum Keys {
        static let enabled = "weeklyTidyEnabled"
        static let lastRun = "weeklyTidyLastRun"
        static let reviewed = "weeklyTidyReviewed"
        static let reviews = "weeklyTidyReviews"
    }
    private weak var store: SessionStore?
    private weak var tabs: TabsModel?
    private var timer: Timer?
    /// The last activity each conversation had when it was judged, so it is
    /// judged again only once something new happened in it.
    private var reviewed: [String: Double]
    private let queue = DispatchQueue(label: "ClaudeHub.WeeklyTidy")
    private var watcher: DispatchSourceFileSystemObject?
    private var inboxCheck: DispatchWorkItem?

    private init() {
        enabled = defaults.bool(forKey: Keys.enabled)
        reviewed = defaults.dictionary(forKey: Keys.reviewed) as? [String: Double] ?? [:]
        report = Self.loadReport()
        if let data = defaults.data(forKey: Keys.reviews),
           let saved = try? JSONDecoder().decode([String: Review].self, from: data) {
            // A review nobody answered within a month is not coming back.
            reviews = saved.filter { $0.value.started > Date().addingTimeInterval(-30 * 86_400) }
        }
    }

    func attach(store: SessionStore, tabs: TabsModel) {
        guard self.store == nil else { return }
        self.store = store
        self.tabs = tabs
        timer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            self?.runIfDue()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in self?.runIfDue() }
        watchInbox()
        // Answered while this app was closed.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.readInbox() }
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
        notify(body)
    }

    private func notify(_ body: String) {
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
        guard let result = report?.projects.first(where: { $0.path == path }) else { return 0 }
        let moved = Set(trash(result.done.map(\.id)).moved)
        removeFromReport { project in
            if project.path == path { project.done.removeAll { moved.contains($0.id) } }
        }
        return moved.count
    }

    /// The open ones of a project to the Trash, for when they were dealt with
    /// elsewhere. Not the ones a review session has in hand.
    @discardableResult
    func trashOpen(in path: String) -> Int {
        guard let result = report?.projects.first(where: { $0.path == path }) else { return 0 }
        let moved = Set(trash(unreviewed(in: result).map(\.id)).moved)
        removeFromReport { project in
            if project.path == path { project.open.removeAll { moved.contains($0.id) } }
        }
        return moved.count
    }

    private struct TrashOutcome {
        var moved: [String] = []
        var pinned: [String] = []
        var inTab: [String] = []
        var changed: [String] = []
        var failed: [String] = []
        var gone: [String] = []
    }

    /// Moves chats to the Trash, but not one pinned since, nor one open in a
    /// tab, nor one with something new in it since it was judged: that is not
    /// the chat that was judged any more.
    private func trash(_ ids: [String]) -> TrashOutcome {
        var outcome = TrashOutcome()
        guard let store else { return outcome }
        let byID = Dictionary(store.projects.flatMap(\.sessions).map { ($0.id, $0) }) { first, _ in first }
        var sessions: [ClaudeSession] = []
        for id in ids {
            guard let session = byID[id] else { outcome.gone.append(id); continue }
            if store.pinnedSessionIDs.contains(id) {
                outcome.pinned.append(id)
            } else if SessionStore.openSessionIDs.contains(id) {
                outcome.inTab.append(id)
            } else if let judged = reviewed[id], judged != session.lastActivity.timeIntervalSince1970 {
                outcome.changed.append(id)
            } else {
                sessions.append(session)
            }
        }
        let failed = Set(store.delete(sessions).map(\.id))
        outcome.moved = sessions.map(\.id).filter { !failed.contains($0) }
        outcome.failed = sessions.map(\.id).filter { failed.contains($0) }
        store.refresh()
        return outcome
    }

    // MARK: - Review with Claude

    /// The open chats of a project not handed to a review yet, in the order
    /// the next review takes them.
    func unreviewed(in project: ProjectResult) -> [OpenSession] {
        let busy = Set(reviews.values.flatMap(\.chats))
        return project.open.filter { !busy.contains($0.id) }
    }

    func reviewsRunning(in path: String) -> [Review] {
        reviews.values.filter { $0.path == path }.sorted { $0.started < $1.started }
    }

    /// A new session in the project that checks the next batch of open items,
    /// goes through what is left with you, and answers which old chats can go.
    func startReview(for path: String) {
        guard let tabs, let store, let result = report?.projects.first(where: { $0.path == path }) else { return }
        let byID = Dictionary(store.projects.flatMap(\.sessions).map { ($0.id, $0) }) { first, _ in first }
        let waiting = unreviewed(in: result).filter { byID[$0.id] != nil }
        let batch = Array(waiting.prefix(Self.reviewBatch))
        guard !batch.isEmpty else { return }
        let review = Review(id: Self.newReviewID(), path: path, name: result.name, started: Date(),
                            chats: batch.map(\.id))

        let formatter = DateFormatter()
        formatter.dateFormat = "d MMM"
        let inbox = (Self.inbox.path as NSString).abbreviatingWithTildeInPath
        let more = waiting.count > batch.count ? " (the first \(batch.count) of \(waiting.count))" : ""
        var text = "Weekly tidy of \(result.name): older chats that still seemed to have something open"
            + "\(more). The items were read from the transcripts only, so some may be done already.\n"
        var folders: Set<String> = []
        for (index, chat) in batch.enumerated() {
            let session = byID[chat.id]
            let date = session.map { formatter.string(from: $0.lastActivity) } ?? ""
            text += "\n\(index + 1). \(chat.title) · \(date) · \(chat.id.prefix(8))\n"
            for item in chat.items { text += "   - \(item)\n" }
            if let folder = session?.fileURL.deletingLastPathComponent().path {
                folders.insert((folder as NSString).abbreviatingWithTildeInPath)
            }
        }
        text += """

            Please:
            1. Check each item against how things are now (code, git, files, and the tools you have), \
            without changing anything yet. Then give me a short overview per chat: done, still open or \
            unclear.
            2. Go through what is still open with me, one at a time. What we leave for later stays in \
            this chat.
            3. Then propose per numbered chat: Trash (nothing in it that is not handled or kept here) or \
            keep (and why). Ask me before writing anything.
            4. Once I agree, tell ClaudeHub, with the numbers to the Trash and nothing else:
               echo '{"trash":[1,2,3]}' > \(inbox)/review-\(review.id).json
               ClaudeHub moves those chats to the Trash (recoverable in Finder) and answers in a few \
            seconds in \(inbox)/review-\(review.id).done.
            Reply in the language the items are written in.
            """
        if folders.count == 1, let folder = folders.first {
            text += "\nA chat's full transcript, if an item needs more context: \(folder)/<the 8 characters>*.jsonl"
        }

        reviews[review.id] = review
        saveReviews()
        tabs.openNewSession(cwd: path)
        guard let tab = tabs.activeTab, tab.cwd == path else { return }
        _ = TerminalManager.shared.terminal(for: tab)
        TerminalManager.shared.submitWhenReady(text, to: tab.id)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Forgets a review that will not answer; its chats can go to another.
    func cancelReview(_ id: String) {
        reviews[id] = nil
        saveReviews()
    }

    private static func newReviewID() -> String {
        String(format: "%08x", UInt32.random(in: .min ... .max))
    }

    /// Where a review session leaves its answer. Shared by every ClaudeHub on
    /// this Mac; each one takes only the answers to its own reviews.
    static var inbox: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/ClaudeHub/tidy")
    }

    private func watchInbox() {
        guard watcher == nil else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.inbox, withIntermediateDirectories: true)
        // Answers from long ago are of no use to anyone.
        let old = Date().addingTimeInterval(-30 * 86_400)
        for file in (try? fm.contentsOfDirectory(at: Self.inbox, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        where file.lastPathComponent.hasPrefix("review-") {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, modified < old { try? fm.removeItem(at: file) }
        }
        let fd = open(Self.inbox.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in
            // A moment for the writer to finish.
            self?.inboxCheck?.cancel()
            let work = DispatchWorkItem { self?.readInbox() }
            self?.inboxCheck = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        watcher = source
    }

    private func readInbox() {
        guard !reviews.isEmpty, let files = try? FileManager.default.contentsOfDirectory(
            at: Self.inbox, includingPropertiesForKeys: nil) else { return }
        // Just started, and the sidebar not read yet: every chat would look gone.
        guard let store, !store.projects.isEmpty else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.readInbox() }
            return
        }
        for file in files where file.pathExtension == "json" && file.lastPathComponent.hasPrefix("review-") {
            let id = String(file.deletingPathExtension().lastPathComponent.dropFirst("review-".count))
            guard let review = reviews[id], let data = try? Data(contentsOf: file) else { continue }
            try? FileManager.default.removeItem(at: file)
            guard let numbers = Self.numbers(in: data) else {
                answer(review, "ClaudeHub could not read that. Write exactly {\"trash\":[1,2,3]} with the "
                       + "numbers of the chats that can go, or {\"trash\":[]} to keep them all.")
                continue
            }
            conclude(review, trash: numbers)
        }
    }

    /// `{"trash":[1,2,3]}`, numbers or numbers written as text.
    private static func numbers(in data: Data) -> [Int]? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = json["trash"] as? [Any] else { return nil }
        var numbers: [Int] = []
        for value in list {
            if let number = value as? Int { numbers.append(number) }
            else if let text = value as? String, let number = Int(text.trimmingCharacters(in: .whitespaces)) {
                numbers.append(number)
            } else { return nil }
        }
        return numbers
    }

    private func conclude(_ review: Review, trash numbers: [Int]) {
        var picked: [String] = []
        for number in numbers where review.chats.indices.contains(number - 1) {
            let id = review.chats[number - 1]
            if !picked.contains(id) { picked.append(id) }
        }
        let unknown = numbers.filter { !review.chats.indices.contains($0 - 1) }
        let outcome = trash(picked)
        reviews[review.id] = nil
        saveReviews()
        // The whole batch is dealt with: what went is gone, what stays was
        // looked at together and stays in the sidebar.
        let batch = Set(review.chats)
        removeFromReport { project in
            if project.path == review.path { project.open.removeAll { batch.contains($0.id) } }
        }

        func numbered(_ ids: [String]) -> String {
            ids.compactMap { id in review.chats.firstIndex(of: id).map { String($0 + 1) } }
                .joined(separator: ", ")
        }
        var lines = [outcome.moved.isEmpty ? "Nothing was moved to the Trash."
                                           : "Moved to the Trash: \(numbered(outcome.moved))."]
        if !outcome.pinned.isEmpty { lines.append("Left alone, pinned: \(numbered(outcome.pinned)).") }
        if !outcome.inTab.isEmpty { lines.append("Left alone, open in a tab: \(numbered(outcome.inTab)).") }
        if !outcome.changed.isEmpty {
            lines.append("Left alone, new messages since the tidy read it: \(numbered(outcome.changed)).")
        }
        if !outcome.failed.isEmpty { lines.append("Could not be moved: \(numbered(outcome.failed)).") }
        if !outcome.gone.isEmpty { lines.append("Already gone: \(numbered(outcome.gone)).") }
        if !unknown.isEmpty {
            lines.append("No such chat: \(unknown.map(String.init).joined(separator: ", ")).")
        }
        lines.append("The other chats stay in the sidebar. Chats in the Trash can be put back from Finder.")
        answer(review, lines.joined(separator: "\n"))

        let count = outcome.moved.count
        notify("\(review.name): \(count) old chat\(count == 1 ? "" : "s") moved to the Trash after the review.")
    }

    private func answer(_ review: Review, _ text: String) {
        let url = Self.inbox.appendingPathComponent("review-\(review.id).done")
        try? Data((text + "\n").utf8).write(to: url)
    }

    private func saveReviews() {
        if let data = try? JSONEncoder().encode(reviews) { defaults.set(data, forKey: Keys.reviews) }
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

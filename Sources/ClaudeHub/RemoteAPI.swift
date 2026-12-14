import AppKit
import CryptoKit

/// What the remote web app can ask, answered from the same models the window
/// uses. Runs on the main queue, like everything that touches them.
enum RemoteAPI {
    static func respond(to request: HTTPRequest, remote: RemoteAccess) -> HTTPResponse {
        // A device link, /p/<pairing code>: the page, plus a cookie so the
        // rest of the app loads for this device. A wrong code is a 404 that
        // counts towards the lockout.
        if request.method == "GET", request.path.hasPrefix("/p/") {
            let code = String(request.path.dropFirst(3))
            guard remote.isPaired(request, code: code) else { return .notFound }
            var response = page()
            // On the bridge, __Host-: Secure, this host only, so no other
            // site under the same domain can set it in its place.
            response.headers["Set-Cookie"] = RemoteAccess.isBridge(request)
                ? "__Host-ch_device=\(code); Path=/; Max-Age=31536000; HttpOnly; Secure; SameSite=Strict"
                : "ch_device=\(code); Path=/; Max-Age=31536000; HttpOnly; SameSite=Strict"
            return response
        }
        // Something a conversation opened, through a ticket the page asked for.
        if request.method == "GET", request.path.hasPrefix("/v/") {
            return OpenedFiles.serve(request) ?? .notFound
        }
        let staticFiles: Set<String> = ["/", "/index.html", "/manifest.webmanifest", "/icon.png", "/icon-192.png",
                                        "/icon-512.png", "/sw.js"]
        if request.method == "GET", staticFiles.contains(request.path) {
            // Behind the bridge, nothing shows without the device's cookie.
            if RemoteAccess.isBridge(request),
               !remote.isPaired(request, code: RemoteAccess.cookie("__Host-ch_device", in: request)) {
                return .notFound
            }
            switch request.path {
            case "/manifest.webmanifest": return manifest(request, remote: remote)
            case "/icon.png", "/icon-192.png", "/icon-512.png": return icon(request.path)
            case "/sw.js": return serviceWorker()
            default: return page()
            }
        }
        guard request.path.hasPrefix("/api/") else { return .notFound }
        // Only JSON: a form or a text/plain POST from another page, which
        // needs no permission to send, is refused before it is read.
        if request.method == "POST", !RemoteServer.takesRawBody(request.path),
           !(request.headers["content-type"] ?? "").lowercased().hasPrefix("application/json") {
            return RemoteAccess.isBridge(request) ? .notFound : .error("Expected JSON.", status: 415)
        }
        if request.method == "POST", request.path == "/api/login" { return signIn(request, remote: remote) }
        if let refusal = remote.authorize(request) { return refusal }
        guard let store = remote.store, let tabs = remote.tabs, let accounts = remote.accounts else {
            return .error("ClaudeHub has no window open on the Mac.", status: 503)
        }
        let models = Models(remote: remote, store: store, tabs: tabs, accounts: accounts, usage: remote.usage,
                            cursorUsage: remote.cursorUsage)

        switch (request.method, request.path) {
        case ("GET", "/api/state"): return .json(state(models))
        case ("GET", "/api/projects"): return .json(projects(models))
        case ("GET", "/api/tab"): return tabDetail(models, request)
        case ("POST", "/api/send"): return send(models, request)
        case ("POST", "/api/key"): return key(models, request)
        case ("POST", "/api/open"): return open(models, request)
        case ("POST", "/api/new"): return newSession(models, request)
        case ("POST", "/api/start"): return start(models, request)
        case ("POST", "/api/restart"): return restart(models, request)
        case ("POST", "/api/delete"): return delete(models, request)
        case ("POST", "/api/view"): return view(models, request)
        case ("POST", "/api/snapshot"): return snapshot(models, request)
        case ("POST", "/api/sudo"): return sudo(models, request)
        case ("POST", "/api/account"): return switchAccount(models, request)
        case ("GET", "/api/push/key"): return .json(["key": RemotePush.shared.publicKey])
        case ("POST", "/api/push/subscribe"): return subscribe(request)
        case ("POST", "/api/push/unsubscribe"): return unsubscribe(request)
        case ("POST", "/api/upload"): return upload(models, request)
        case ("POST", "/api/transcribe"): return transcribe(request)
        default: return .notFound
        }
    }

    private struct Models {
        let remote: RemoteAccess
        let store: SessionStore
        let tabs: TabsModel
        let accounts: AccountStore
        let usage: UsageStore?
        let cursorUsage: CursorUsageStore?
    }

    // MARK: - Overview

    private static func state(_ m: Models) -> [String: Any] {
        m.remote.refreshLimitsIfStale()
        m.remote.refreshSessionsIfStale()
        let chats = m.tabs.tabs.filter(\.isChat)
            .enumerated()
            .sorted { lhs, rhs in
                let (a, b) = (rank(lhs.element), rank(rhs.element))
                return a != b ? a < b : lhs.offset < rhs.offset
            }
            .map { describe($0.element) }
        var state: [String: Any] = [
                "tabs": chats, "sessions": sessions(m), "accounts": accounts(m),
                "mac": RemoteAccess.computerName,
                // What this build of the server takes. The page is read from
                // disk on every request, so a newer page can meet an app that
                // has not been restarted yet, and it asks before it uses these.
                "features": ["parts", "restart", "paste", "view", "snapshot", "suggest", "delete", "sudo", "sendNow", "keys",
                             "clearDraft"]
                    + (Dictation.isAvailable ? ["voice"] : [])]
        if let cursor = m.cursorUsage, cursor.isAvailable { state["cursor"] = cursorUsage(cursor) }
        return state
    }

    /// Cursor's plan, as the Mac's sidebar shows it: the weekly pool its own
    /// models draw on, and everything outside it. The page decides when it is
    /// worth a line; the account sheet always has it.
    private static func cursorUsage(_ cursor: CursorUsageStore) -> [String: Any] {
        var value: [String: Any] = [
            "label": cursor.planName.map { "Cursor \($0)" } ?? "Cursor",
            "pool": window(cursor.included),
            "other": window(cursor.other),
            "models": CursorUsageStore.includedModels,
        ]
        if let problem = cursor.problem { value["problem"] = problem }
        return value
    }

    /// Every recent conversation in one list, open in a tab or not: what the
    /// app shows first, sorted into needs-you, working and recent by the page.
    /// An open tab speaks for its session — its live status, its account.
    private static func sessions(_ m: Models) -> [[String: Any]] {
        let manager = TerminalManager.shared
        let hidden = m.store.hiddenSessionIDs
        var openBySession: [String: TerminalTab] = [:]
        for tab in m.tabs.tabs where tab.isChat {
            if let id = tab.sessionID { openBySession[id] = tab }
        }
        var seen = Set<String>()
        var list: [[String: Any]] = []

        func entry(tab: TerminalTab?, session: ClaudeSession?, project: String) -> [String: Any] {
            var item: [String: Any] = ["project": project]
            if let session {
                item["session"] = session.id
                item["title"] = session.title
                item["last"] = session.lastActivity.timeIntervalSince1970
                item["cursor"] = session.isCursor
            }
            if let tab {
                let open = describe(tab)
                item["tab"] = tab.id
                item["title"] = item["title"] ?? open["title"]
                item["activity"] = open["activity"]
                item["account"] = open["account"]
                item["cursor"] = tab.isCursor
                if let limit = open["limit"] { item["limit"] = limit }
                if let since = open["workingSince"] { item["workingSince"] = since }
                if let finished = manager.finishedAt(tab.id)?.timeIntervalSince1970,
                   finished > (item["last"] as? Double ?? 0) {
                    item["last"] = finished
                }
                if item["last"] == nil, let launched = manager.launchDate(of: tab.id) {
                    item["last"] = launched.timeIntervalSince1970
                }
            } else {
                item["activity"] = "closed"
            }
            return item
        }

        let recent = m.store.projects
            .flatMap { project in project.sessions.map { (project.name, $0) } }
            .filter { !hidden.contains($0.1.id) }
            .sorted { $0.1.lastActivity > $1.1.lastActivity }
            .prefix(80)
        for (project, session) in recent {
            seen.insert(session.id)
            list.append(entry(tab: openBySession[session.id], session: session, project: project))
        }
        // Open tabs the sidebar does not know yet: a new session before its
        // first answer, a Cursor chat still finding its id.
        for tab in m.tabs.tabs where tab.isChat && !(tab.sessionID.map(seen.contains) ?? false) {
            list.append(entry(tab: tab, session: nil, project: TabsModel.folderName(tab.cwd)))
        }
        return list
    }

    /// The ones that want you first, then the ones at work.
    private static func rank(_ tab: TerminalTab) -> Int {
        switch TerminalManager.shared.activity(of: tab.id) {
        case .needsInput: return 0
        case .finished: return 1
        case .busy, .background: return 2
        case .idle: return 3
        case .stopped: return 4
        case .dead: return 5
        }
    }

    private static func describe(_ tab: TerminalTab) -> [String: Any] {
        let manager = TerminalManager.shared
        var info: [String: Any] = [
            "id": tab.id,
            "title": tab.title,
            "folder": TabsModel.folderName(tab.cwd),
            "activity": name(of: manager.activity(of: tab.id)),
            "cursor": tab.isCursor,
        ]
        // sudo waiting on your password: what it will run, and the key the
        // answer is sealed to.
        if let ask = SudoAsk.shared.request(for: tab.id) {
            info["sudo"] = ["id": ask.id, "command": ask.command, "key": SudoAsk.publicKey(of: ask),
                            "since": ask.since.timeIntervalSince1970]
        }
        if tab.isCursor {
            info["account"] = "Cursor"
        } else {
            info["account"] = manager.profile(of: tab).map(TabsModel.shortLabel) ?? "signed-in account"
        }
        if let session = tab.sessionID { info["session"] = session }
        if let at = manager.finishedAt(tab.id) { info["finishedAt"] = at.timeIntervalSince1970 }
        // For "Working · 3m 12s" when the screen has no timer to read.
        if let since = manager.workingSince(of: tab.id) { info["workingSince"] = since.timeIntervalSince1970 }
        if let notice = manager.limitNotices[tab.id] { info["limit"] = notice }
        // On another account than the one picked now: the page offers to move it.
        if manager.runsOnOtherAccount(tab) {
            info["moveTo"] = TokenStore.activeProfile.map(TabsModel.shortLabel) ?? "the signed-in account"
        }
        return info
    }

    private static func name(of activity: TerminalActivity) -> String {
        switch activity {
        case .stopped: return "stopped"
        case .idle: return "idle"
        case .busy: return "busy"
        case .background: return "background"
        case .finished: return "finished"
        case .needsInput: return "needsInput"
        case .dead: return "dead"
        }
    }

    /// The accounts as the menu on the Mac lists them, with the same "most
    /// room" verdict: `room` is the score it compares (higher is better),
    /// `best` marks the winner.
    private static func accounts(_ m: Models) -> [[String: Any]] {
        let active = m.accounts.activeProfile
        // A saved account that is the signed-in account itself stands in for
        // it, as in the menu, so the same account is not listed twice.
        let twin = m.accounts.signedInTwin
        let signedIn = (session: m.usage?.signedInSession, week: m.usage?.signedInWeek)
        let roomiest = m.accounts.roomiest(signedIn: twin == nil ? signedIn : (nil, nil))
        var list: [[String: Any]] = []
        if twin == nil {
            var entry: [String: Any] = [
                "name": NSNull(),
                "label": m.accounts.current?.email ?? "Signed-in account",
                "active": active == nil,
            ]
            entry["session"] = window(signedIn.session)
            entry["week"] = window(signedIn.week)
            if let room = AccountStore.headroom(session: signedIn.session, week: signedIn.week) {
                entry["room"] = room
            }
            if roomiest == .signedIn { entry["best"] = true }
            list.append(entry)
        }
        for profile in m.accounts.tokenProfiles {
            let status = m.accounts.status(of: profile)
            let isActive = profile == active || (active == nil && profile == twin)
            var entry: [String: Any] = ["name": profile, "label": profile, "active": isActive]
            entry["session"] = window(status.session)
            entry["week"] = window(status.week)
            if let problem = status.problem {
                entry["problem"] = problem
                entry["problemShort"] = status.locked ? "Locked in the keychain"
                    : status.isOrganizationRefusal ? "No subscription access" : "Token rejected"
            } else if let room = AccountStore.headroom(session: status.session, week: status.week) {
                entry["room"] = room
            }
            if roomiest == .saved(profile) { entry["best"] = true }
            list.append(entry)
        }
        return list
    }

    private static func window(_ window: UsageWindow?) -> Any {
        guard let window else { return NSNull() }
        var value: [String: Any] = ["percent": window.percent, "resets": window.resets]
        if let at = window.resetsAt { value["resetsAt"] = at.timeIntervalSince1970 }
        return value
    }

    private static func projects(_ m: Models) -> [[String: Any]] {
        m.remote.refreshSessionsIfStale()
        let hidden = m.store.hiddenSessionIDs
        return m.store.projects
            .sorted { $0.lastActivity > $1.lastActivity }
            .prefix(25)
            .map { project in
                let sessions = project.sessions
                    .filter { !hidden.contains($0.id) }
                    .sorted { $0.lastActivity > $1.lastActivity }
                    .prefix(8)
                    .map { session -> [String: Any] in
                        [
                            "id": session.id,
                            "title": session.title,
                            "last": session.lastActivity.timeIntervalSince1970,
                            "cursor": session.isCursor,
                            "open": m.tabs.tab(forSessionID: session.id) != nil,
                        ]
                    }
                return [
                    "name": project.name,
                    "path": project.path,
                    "last": project.lastActivity.timeIntervalSince1970,
                    "sessions": Array(sessions),
                ]
            }
    }

    // MARK: - One conversation

    private static func tab(_ m: Models, _ id: String?) -> TerminalTab? {
        guard let id else { return nil }
        return m.tabs.tabs.first { $0.id == id && $0.isChat }
    }

    private static func tabDetail(_ m: Models, _ request: HTTPRequest) -> HTTPResponse {
        guard let tab = tab(m, request.query["id"]) else {
            return .error("This session is no longer open on the Mac.", status: 410)
        }
        let manager = TerminalManager.shared
        // Looking at it here is looking at it.
        manager.markRead(tab.id)
        m.remote.noteViewed(tab.id)

        var result: [String: Any] = ["tab": describe(tab)]
        let screen = manager.screenText(of: tab.id) ?? ""
        result["screen"] = screen
        if manager.activity(of: tab.id) == .needsInput {
            result["options"] = options(in: screen)
        }
        if let suggestion = manager.suggestion(in: tab.id) { result["suggestion"] = suggestion }
        // What sits in the prompt on the Mac, typed there or brought back
        // with ↑: out of sight here otherwise, and a message from here would
        // be typed into the middle of it.
        // Not while a message is being typed in from here: that is no draft.
        if manager.activity(of: tab.id) != .needsInput, !manager.isRestoring(tab.id),
           let draft = manager.draft(in: tab.id) {
            result["draft"] = draft
        }
        let from = Int(request.query["from"] ?? "") ?? -1
        if tab.isConversation, let session = tab.sessionID,
           let url = m.remote.transcriptURL(for: session) {
            let chunk = RemoteTranscript.read(url, from: from)
            result["entries"] = chunk.entries
            result["next"] = chunk.next
            result["reset"] = chunk.reset
            // The agents at work for it, as the list under the prompt on the
            // Mac shows them: only while the session itself runs.
            if manager.isRunning(tab.id) {
                result["agents"] = RemoteTranscript.runningAgents(of: url, since: manager.launchDate(of: tab.id))
            }
        } else {
            result["entries"] = [[String: Any]]()
            result["next"] = from
        }
        return .json(result)
    }

    /// The numbered choices a permission prompt or a question offers, read
    /// off the bottom of the screen: `❯ 1. Yes`, `2. Yes, and don't ask again`.
    private static func options(in screen: String) -> [[String: String]] {
        let pattern = #"^[\s│]*(?:[❯›>]\s*)?(\d{1,2})[.)]\s+(.+?)[\s│]*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        var found: [(number: Int, label: String)] = []
        for line in screen.components(separatedBy: "\n").suffix(40) {
            let range = NSRange(line.startIndex..., in: line)
            guard let match = regex.firstMatch(in: line, range: range),
                  let numberRange = Range(match.range(at: 1), in: line),
                  let labelRange = Range(match.range(at: 2), in: line),
                  let number = Int(line[numberRange]) else { continue }
            found.append((number, String(line[labelRange])))
        }
        // The last list that counts up from 1: anything above it on screen is
        // history.
        guard let start = found.lastIndex(where: { $0.number == 1 }) else { return [] }
        var choices: [[String: String]] = []
        for (offset, option) in found[start...].enumerated() {
            guard option.number == offset + 1 else { break }
            choices.append(["key": String(option.number), "label": option.label])
        }
        return choices
    }

    private static func send(_ m: Models, _ request: HTTPRequest) -> HTTPResponse {
        let body = request.json
        guard let tab = tab(m, body["id"] as? String) else {
            return .error("This session is no longer open on the Mac.", status: 410)
        }
        // Text, or text with pictures in it: `parts` is the message in order,
        // each part `{"text": …}` or `{"image": <path of an upload>}`.
        var steps: [PasteMemory.Step] = []
        var text = body["text"] as? String ?? ""
        if let parts = body["parts"] as? [[String: Any]] {
            text = ""
            for part in parts {
                if let piece = part["text"] as? String {
                    // Typed, as it was: a paste is what the person pasted.
                    text += piece
                    if !piece.isEmpty { steps.append(.typed(typedText(piece))) }
                } else if let piece = part["paste"] as? String {
                    text += piece
                    if !piece.isEmpty { steps.append(.paste(typedText(piece))) }
                } else if let path = part["image"] as? String {
                    guard let file = uploadedImage(path) else {
                        return .error("That picture is no longer on the Mac. Add it again.", status: 410)
                    }
                    steps.append(.image(file))
                }
            }
        }
        let hasImages = steps.contains { if case .image = $0 { return true } else { return false } }
        let hasPastes = steps.contains { if case .paste = $0 { return true } else { return false } }
        guard hasImages || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .error("Nothing to send.", status: 400)
        }
        let force = body["force"] as? Bool ?? false
        let manager = TerminalManager.shared
        guard manager.isRunning(tab.id) else {
            return .error("This session is not running. Start it first.", status: 409, extra: ["code": "stopped"])
        }
        if manager.activity(of: tab.id) == .needsInput, !force {
            return .error("Claude is asking something. Answer that first.", status: 409,
                          extra: ["code": "question"])
        }
        // Text left in the prompt on the Mac would end up in front of this
        // message — say so rather than send a mix of the two.
        if !force, let draft = manager.draft(in: tab.id) {
            return .error("There is unsent text in this session on the Mac.", status: 409,
                          extra: ["code": "draft", "draft": draft])
        }
        if manager.isRestoring(tab.id) {
            return .error("The session is still taking the last message in. Try again in a moment.", status: 409)
        }
        // While Claude works: at once, as Claude Code's send-now key does,
        // rather than after the step it is on.
        let now = body["now"] as? Bool ?? false
        let taken = hasImages || hasPastes
            ? manager.submit(steps, to: tab.id, now: now)
            : manager.submit(typedText(text), to: tab.id, now: now)
        guard taken else {
            return .error("The session did not take it.", status: 409)
        }
        return .json(["ok": true])
    }

    /// An upload from this device that is a picture, as a PNG: that is the
    /// form Claude Code takes off the clipboard. Only files in the uploads
    /// folder qualify, so a message cannot put any other file of the Mac's on
    /// the clipboard.
    private static func uploadedImage(_ path: String) -> URL? {
        let folder = uploadsRoot.resolvingSymlinksInPath().path + "/"
        let file = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        guard file.path.hasPrefix(folder), FileManager.default.fileExists(atPath: file.path) else { return nil }
        if file.pathExtension.lowercased() == "png" { return file }
        let png = file.deletingPathExtension().appendingPathExtension("png")
        if FileManager.default.fileExists(atPath: png.path) { return png }
        guard let data = try? Data(contentsOf: file),
              let converted = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]),
              (try? converted.write(to: png)) != nil else { return nil }
        return png
    }

    private static var uploadsRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/ClaudeHub/uploads")
    }

    /// What a message may put into the terminal: text, line breaks and tabs.
    /// Escape and the other control characters would act as keystrokes — end
    /// the paste, switch modes — rather than be read as part of the message.
    private static func typedText(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { scalar in
            switch scalar.value {
            case 0x09, 0x0A: return true
            case 0x00...0x1F, 0x7F, 0x80...0x9F: return false
            default: return true
            }
        }))
    }

    private static let keys: [String: String] = [
        "enter": "\r", "esc": "\u{1b}", "tab": "\t", "shift-tab": "\u{1b}[Z",
        "up": "\u{1b}[A", "down": "\u{1b}[B", "left": "\u{1b}[D", "right": "\u{1b}[C",
        "backspace": "\u{7f}", "send-now": TerminalManager.sendNowKey,
        "1": "1", "2": "2", "3": "3", "4": "4", "5": "5", "6": "6", "7": "7", "8": "8", "9": "9",
    ]

    private static func key(_ m: Models, _ request: HTTPRequest) -> HTTPResponse {
        let body = request.json
        guard let tab = tab(m, body["id"] as? String) else {
            return .error("This session is no longer open on the Mac.", status: 410)
        }
        if body["key"] as? String == "clear-draft" { return clearDraft(tab.id) }
        // A few keys in one go, a beat apart: moving through a menu and
        // picking, without a round trip per key.
        if let names = body["keys"] as? [String] {
            let sequences = names.compactMap { keys[$0] }
            guard !sequences.isEmpty, sequences.count == names.count, names.count <= 30,
                  !names.contains("send-now") else {
                return .error("Unknown key.", status: 400)
            }
            guard TerminalManager.shared.isRunning(tab.id) else {
                return .error("This session is not running.", status: 409)
            }
            for (index, sequence) in sequences.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08 * Double(index)) {
                    TerminalManager.shared.press(sequence, in: tab.id)
                }
            }
            return .json(["ok": true])
        }
        guard let name = body["key"] as? String, let sequence = keys[name] else {
            return .error("Unknown key.", status: 400)
        }
        // With text in the prompt on the Mac, send-now would send that too.
        if name == "send-now", TerminalManager.shared.draft(in: tab.id) != nil {
            return .error("There is unsent text in this session on the Mac.", status: 409)
        }
        guard TerminalManager.shared.press(sequence, in: tab.id) else {
            return .error("This session is not running.", status: 409)
        }
        return .json(["ok": true])
    }

    /// Empties the prompt on the Mac, whatever is in it and wherever its
    /// caret is.
    ///
    /// The screen first: Claude Code only rewrites the cells it thinks have
    /// changed, so a row the terminal once fell out of step on keeps old
    /// letters, and an empty prompt reads as text nobody can clear. ⌃L has
    /// Claude Code paint the whole screen again, typed text included; what
    /// was only left on the screen is gone, and nothing else changes.
    ///
    /// Then one Ctrl-C, which Claude Code takes as "clear the input" and
    /// keeps in its history. Only while Claude waits for you: while it works
    /// the same key stops it, and on an empty prompt two in a row quit, so it
    /// is sent once, only over text the fresh screen still shows, and not
    /// again to the same session while Claude Code waits for the second.
    private static func clearDraft(_ tabID: String) -> HTTPResponse {
        let manager = TerminalManager.shared
        guard manager.draft(in: tabID) != nil else { return .json(["ok": true, "cleared": true]) }
        if let refusal = waitsForMessage(tabID) { return refusal }
        guard manager.press("\u{0c}", in: tabID) else {
            return .error("This session is not running.", status: 409)
        }
        var response = HTTPResponse.json([:])
        response.later = { reply in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                // Gone with the repaint: the prompt was empty all along.
                guard let draft = manager.draft(in: tabID) else {
                    return reply(.json(["ok": true, "cleared": true]))
                }
                if let refusal = waitsForMessage(tabID) { return reply(refusal) }
                if let last = clearedAt[tabID], Date().timeIntervalSince(last) < 4 {
                    return reply(.json(["ok": true, "cleared": false]))
                }
                guard manager.press("\u{03}", in: tabID) else {
                    return reply(.error("This session is not running.", status: 409))
                }
                clearedAt[tabID] = Date()
                // The prompt redraws a moment later; the answer says whether
                // it did, and what it held.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    reply(.json(["ok": true, "cleared": manager.draft(in: tabID) == nil, "draft": draft]))
                }
            }
        }
        return response
    }

    /// When a session's prompt was last cleared from here: a second Ctrl-C
    /// soon after the first would quit Claude Code if the prompt is empty.
    private static var clearedAt: [String: Date] = [:]

    /// Nil when the session waits for a message; otherwise the answer that
    /// says why its prompt is not cleared from here now.
    private static func waitsForMessage(_ tabID: String) -> HTTPResponse? {
        switch TerminalManager.shared.activity(of: tabID) {
        case .idle, .finished:
            return nil
        case .busy, .background:
            return .error("Claude is working. Clear it once it is done, or on the Mac.", status: 409)
        default:
            return .error("This session is not waiting for a message.", status: 409)
        }
    }

    // MARK: - Opening and starting

    private static func open(_ m: Models, _ request: HTTPRequest) -> HTTPResponse {
        guard let id = request.json["session"] as? String,
              let session = m.store.projects.lazy.flatMap(\.sessions).first(where: { $0.id == id }) else {
            return .error("That session is gone.", status: 410)
        }
        m.tabs.openSession(session)
        guard let tab = m.tabs.tab(forSessionID: id) else {
            return .error("Could not open it.", status: 409)
        }
        // A tab opened from a phone has no window to start it.
        _ = TerminalManager.shared.terminal(for: tab)
        return .json(["id": tab.id])
    }

    private static func newSession(_ m: Models, _ request: HTTPRequest) -> HTTPResponse {
        // Only folders Claude Code has already worked in: those it trusts, and
        // the only ones a phone has been shown.
        guard let cwd = request.json["cwd"] as? String,
              m.store.projects.contains(where: { $0.path == cwd }),
              FileManager.default.fileExists(atPath: cwd) else {
            return .error("That folder is not one of your projects.", status: 410)
        }
        m.tabs.openNewSession(cwd: cwd)
        guard let tab = m.tabs.activeTab, tab.cwd == cwd else {
            return .error("Could not start it.", status: 409)
        }
        _ = TerminalManager.shared.terminal(for: tab)
        m.store.refreshSoon()
        return .json(["id": tab.id])
    }

    /// Starts a tab that is not running: one restored but never shown, or one
    /// whose process ended.
    private static func start(_ m: Models, _ request: HTTPRequest) -> HTTPResponse {
        guard let tab = tab(m, request.json["id"] as? String) else {
            return .error("This session is no longer open on the Mac.", status: 410)
        }
        let manager = TerminalManager.shared
        if manager.isDead(tab.id) {
            if tab.isCursor { m.tabs.restartCursorChat(tab.id) } else { manager.relaunch(tab) }
        }
        if !manager.isRunning(tab.id) { _ = manager.terminal(for: tab) }
        return .json(["ok": true])
    }

    /// Ends a session and starts it again — what ⌃C and ↻ do on the Mac —
    /// which puts it on the account picked now. Asks first (409, `working`)
    /// when something in it would be cut off.
    private static func restart(_ m: Models, _ request: HTTPRequest) -> HTTPResponse {
        let body = request.json
        guard let tab = tab(m, body["id"] as? String) else {
            return .error("This session is no longer open on the Mac.", status: 410)
        }
        let manager = TerminalManager.shared
        if body["force"] as? Bool != true, let work = manager.workInProgress(of: tab) {
            return .error(work, status: 409, extra: ["code": "working", "work": work])
        }
        if tab.isCursor { m.tabs.restartCursorChat(tab.id) } else { manager.relaunch(tab) }
        // No window to start it from a phone.
        if !manager.isRunning(tab.id) { _ = manager.terminal(for: tab) }
        return .json(["ok": true, "tab": describe(tab)])
    }

    /// Deletes a conversation the way Delete Session… does on the Mac: its
    /// tab closes and its transcript goes to the Trash, where it can still be
    /// fished out. Asks first (409, `working`) when that would cut work off.
    private static func delete(_ m: Models, _ request: HTTPRequest) -> HTTPResponse {
        let body = request.json
        let force = body["force"] as? Bool == true
        let manager = TerminalManager.shared
        let openTab = tab(m, body["tab"] as? String)
        let id = (body["session"] as? String) ?? openTab?.sessionID
        let session = id.flatMap { id in
            m.store.projects.lazy.flatMap(\.sessions).first(where: { $0.id == id })
        }
        // The tabs it is open in. A chat Claude has not written anything for
        // yet has a tab and no transcript, sometimes with a session id whose
        // transcript was never written: then the tab is all there is to delete.
        let tabs = m.tabs.tabs.filter { $0.id == openTab?.id || (id != nil && $0.sessionID == id) }
        guard session != nil || !tabs.isEmpty else {
            return .error("That session is gone.", status: 410)
        }
        if !force, let work = tabs.lazy.compactMap(manager.workInProgress(of:)).first {
            return .error(work, status: 409, extra: ["code": "working", "work": work])
        }
        for tab in tabs { m.tabs.close(tab.id) }
        guard let session else { return .json(["ok": true, "trashed": false]) }
        guard m.store.delete([session]).isEmpty else {
            return .error("It could not be moved to the Trash on the Mac.", status: 500)
        }
        return .json(["ok": true])
    }

    // MARK: - sudo

    /// Your answer to sudo's question: the password sealed to the request's
    /// key, or a refusal. A plain password is taken only from this Mac or the
    /// home network, where no server sits in between.
    private static func sudo(_ m: Models, _ request: HTTPRequest) -> HTTPResponse {
        let body = request.json
        guard let tab = tab(m, body["id"] as? String), let ask = SudoAsk.shared.request(for: tab.id),
              ask.id == body["ask"] as? String else {
            return .error("sudo is no longer waiting for this.", status: 410)
        }
        if body["cancel"] as? Bool == true {
            SudoAsk.shared.finish(ask.id, password: nil)
            return .json(["ok": true])
        }
        if let sealed = body["sealed"] as? [String: Any] {
            guard SudoAsk.shared.finish(ask.id, sealed: sealed) else {
                return .error("The password could not be read. Try again.", status: 400)
            }
            return .json(["ok": true])
        }
        if let password = body["password"] as? String, !password.isEmpty, !RemoteAccess.isBridge(request) {
            SudoAsk.shared.finish(ask.id, password: password)
            return .json(["ok": true])
        }
        return .error("This browser cannot seal the password. Use the https address.", status: 400)
    }

    // MARK: - What a conversation opened on the Mac

    /// A ticket for something this conversation opened: a file, or a page
    /// with what is beside it. Only what the transcript says was opened.
    private static func view(_ m: Models, _ request: HTTPRequest) -> HTTPResponse {
        let body = request.json
        guard let tab = tab(m, body["id"] as? String), let session = tab.sessionID,
              let target = body["target"] as? String else {
            return .error("This session is no longer open on the Mac.", status: 410)
        }
        guard OpenedFiles.wasOpened(target, session: session, transcript: m.remote.transcriptURL(for: session)) else {
            return .error("That was not opened in this conversation.", status: 403)
        }
        let item = OpenedFiles.item(for: target)
        switch item.kind {
        case "image", "html", "pdf", "file":
            let url = URL(fileURLWithPath: item.target)
            return .json(["url": OpenedFiles.ticket(for: url, page: item.kind == "html"), "kind": item.kind])
        case "missing":
            return .error("It is no longer on the Mac.", status: 410)
        default:
            return .error("There is nothing to show for that here.", status: 400)
        }
    }

    /// A picture of a local page this conversation opened — a dev server on
    /// localhost — laid out at the width the phone asks for.
    private static func snapshot(_ m: Models, _ request: HTTPRequest) -> HTTPResponse {
        let body = request.json
        guard let tab = tab(m, body["id"] as? String), let session = tab.sessionID,
              let target = body["target"] as? String, let url = URL(string: target) else {
            return .error("This session is no longer open on the Mac.", status: 410)
        }
        guard OpenedFiles.item(for: target).kind == "localhost",
              OpenedFiles.wasOpened(target, session: session, transcript: m.remote.transcriptURL(for: session)) else {
            return .error("That page was not opened in this conversation.", status: 403)
        }
        let width = CGFloat(min(max((body["width"] as? NSNumber)?.doubleValue ?? 390, 320), 1600))
        var response = HTTPResponse.json([:])
        response.later = { reply in
            PageSnapshot.take(url, width: width) { png, problem in
                guard let png else { return reply(.error(problem ?? "No picture.", status: 502)) }
                let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("ClaudeHub/snapshots", isDirectory: true)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let file = folder.appendingPathComponent("\(UUID().uuidString).png")
                guard (try? png.write(to: file)) != nil else {
                    return reply(.error("Could not keep the picture.", status: 500))
                }
                reply(.json(["url": OpenedFiles.ticket(for: file, page: false)]))
            }
        }
        return response
    }

    private static func switchAccount(_ m: Models, _ request: HTTPRequest) -> HTTPResponse {
        let profile = request.json["profile"] as? String
        if let profile, !m.accounts.tokenProfiles.contains(profile) {
            return .error("No saved account by that name.", status: 410)
        }
        // The same as picking it in the menu: new and restarted sessions use
        // it, open ones stay where they are until they are moved.
        if m.accounts.activeProfile != profile { m.accounts.setActive(profile) }
        return .json(state(m))
    }

    // MARK: - Signing in

    /// A paired device trading a code from the authenticator for a session.
    private static func signIn(_ request: HTTPRequest, remote: RemoteAccess) -> HTTPResponse {
        if let refusal = remote.authorize(request, signingIn: true) { return refusal }
        guard RemoteLogin.shared.isEnabled else { return .json(["session": ""]) }
        guard let code = request.json["code"] as? String,
              let session = remote.signIn(request, code: code) else {
            return .error("That code is not right, or it was already used. Wait for the next one.",
                          status: 401, extra: ["code": "badcode"])
        }
        return .json(["session": session])
    }

    // MARK: - Uploads

    /// A file from the device, kept on this Mac; the answer is its path, which
    /// the web app puts in the message so Claude can open it.
    private static func upload(_ m: Models, _ request: HTTPRequest) -> HTTPResponse {
        guard !request.body.isEmpty else { return .error("The file is empty.", status: 400) }
        let raw = request.headers["x-file-name"].flatMap { $0.removingPercentEncoding } ?? "upload"
        let name = safeFileName(raw)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let fm = FileManager.default
        let folder = uploadsRoot.appendingPathComponent(formatter.string(from: Date()))
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            var file = folder.appendingPathComponent(name)
            var n = 1
            let stem = (name as NSString).deletingPathExtension
            let ext = (name as NSString).pathExtension
            while fm.fileExists(atPath: file.path) {
                n += 1
                file = folder.appendingPathComponent(ext.isEmpty ? "\(stem)-\(n)" : "\(stem)-\(n).\(ext)")
            }
            try request.body.write(to: file)
            return .json(["path": file.path, "name": file.lastPathComponent, "bytes": request.body.count])
        } catch {
            return .error("Could not save the file on the Mac: \(error.localizedDescription)", status: 500)
        }
    }

    /// Speech recorded in the web app, as text: written out on this Mac by
    /// whisper (see `Dictation`), for the page to put in the message box.
    private static func transcribe(_ request: HTTPRequest) -> HTTPResponse {
        guard Dictation.isAvailable else {
            return .error("Dictation needs whisper.cpp and a model on the Mac.", status: 501)
        }
        let wav = request.body
        guard wav.count > 44, Data(wav.prefix(4)) == Data("RIFF".utf8),
              Data(wav.dropFirst(8).prefix(4)) == Data("WAVE".utf8) else {
            return .error("That is not a recording.", status: 400)
        }
        let prompt = request.headers["x-prompt"].flatMap { $0.removingPercentEncoding } ?? ""
        var response = HTTPResponse.json([:])
        response.later = { reply in
            Dictation.transcribe(wav, language: request.query["lang"], prompt: prompt) { result in
                switch result {
                case .success(let text): reply(.json(["text": text]))
                case .failure(let failure): reply(.error(failure.message, status: 502))
                }
            }
        }
        return response
    }

    /// Letters, digits, dot, dash and underscore; no folders, no hidden files.
    private static func safeFileName(_ raw: String) -> String {
        let base = (raw as NSString).lastPathComponent
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        var cleaned = String(base.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        if cleaned.count > 80 { cleaned = String(cleaned.suffix(80)) }
        return cleaned.isEmpty ? "upload" : cleaned
    }

    // MARK: - Notifications

    /// The browser's own subscription object, as `PushSubscription.toJSON()`
    /// gives it. A test goes to that device straight away, so turning
    /// notifications on proves they arrive.
    private static func subscribe(_ request: HTTPRequest) -> HTTPResponse {
        let body = request.json
        guard let endpoint = body["endpoint"] as? String, endpoint.hasPrefix("https://"),
              let keys = body["keys"] as? [String: Any],
              let p256dh = keys["p256dh"] as? String, let auth = keys["auth"] as? String else {
            return .error("Not a push subscription.", status: 400)
        }
        RemotePush.shared.subscribe(.init(endpoint: endpoint, p256dh: p256dh, auth: auth))
        RemotePush.shared.send(title: "Notifications are on",
                               body: "You will hear when a session finishes or needs you while you are away from the Mac.",
                               tab: nil, urgent: false, to: endpoint)
        return .json(["ok": true])
    }

    private static func unsubscribe(_ request: HTTPRequest) -> HTTPResponse {
        if let endpoint = request.json["endpoint"] as? String {
            RemotePush.shared.unsubscribe(endpoint: endpoint)
        }
        return .json(["ok": true])
    }

    // MARK: - The page

    private static func page() -> HTTPResponse {
        guard let data = resource("index.html"), let html = String(data: data, encoding: .utf8) else {
            return HTTPResponse(status: 404, contentType: "text/plain; charset=utf-8",
                                body: Data("The remote page is missing from this build.".utf8))
        }
        return HTTPResponse(
            status: 200, contentType: "text/html; charset=utf-8", body: data,
            headers: ["Content-Security-Policy":
                        "default-src 'self'; script-src \(scriptHashes(html)); style-src 'unsafe-inline'; "
                        + "img-src 'self' data: blob:; connect-src 'self'; worker-src 'self'; "
                        + "manifest-src 'self'; object-src 'none'; base-uri 'none'; form-action 'self'; "
                        + "frame-ancestors 'none'"])
    }

    /// The page's own inline script, by hash: nothing else may run, not even
    /// a script some future bug lets into the page.
    private static func scriptHashes(_ html: String) -> String {
        var hashes: [String] = []
        var rest = html[...]
        while let open = rest.range(of: "<script>"),
              let close = rest.range(of: "</script>", range: open.upperBound..<rest.endIndex) {
            let digest = SHA256.hash(data: Data(rest[open.upperBound..<close.lowerBound].utf8))
            hashes.append("'sha256-\(Data(digest).base64EncodedString())'")
            rest = rest[close.upperBound...]
        }
        return hashes.isEmpty ? "'none'" : hashes.joined(separator: " ")
    }

    /// What shows the notification when a push arrives, and opens the
    /// session when it is tapped — with the app closed.
    private static func serviceWorker() -> HTTPResponse {
        guard let data = resource("sw.js") else { return .error("Not found", status: 404) }
        return HTTPResponse(status: 200, contentType: "text/javascript; charset=utf-8", body: data)
    }

    /// Bundled with the app; read from the source tree in a `swift run` build.
    private static func resource(_ name: String) -> Data? {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("remote/\(name)"),
           let data = try? Data(contentsOf: bundled) {
            return data
        }
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/remote/\(name)")
        return try? Data(contentsOf: source)
    }

    private static func manifest(_ request: HTTPRequest, remote: RemoteAccess) -> HTTPResponse {
        // Where the installed app opens: the device link it was added from,
        // read back off the cookie that link set, so a phone's Home Screen
        // app still starts with its code. Chrome installs nothing without a
        // start_url at all. The id stays "/", so a new pairing code is the
        // same app with a new start, not a second app. No scope: it stays
        // what it was, the device link's folder, so what the viewer opens
        // still leaves the app as before.
        let cookie = RemoteAccess.cookie(RemoteAccess.isBridge(request) ? "__Host-ch_device" : "ch_device",
                                         in: request)
        let start = remote.holdsCurrentCode(cookie) ? "/p/\(cookie ?? "")" : "/"
        let manifest: [String: Any] = [
            "name": "ClaudeHub", "short_name": "ClaudeHub", "display": "standalone",
            "id": "/", "start_url": start,
            "background_color": "#1e1e1e", "theme_color": "#1e1e1e",
            "icons": [
                ["src": "/icon-512.png", "sizes": "512x512", "type": "image/png", "purpose": "any"],
                ["src": "/icon-192.png", "sizes": "192x192", "type": "image/png", "purpose": "any"],
            ],
        ]
        var response = HTTPResponse.json(manifest)
        response.contentType = "application/manifest+json"
        return response
    }

    private static func icon(_ path: String) -> HTTPResponse {
        let data: Data?
        switch path {
        case "/icon-512.png": data = largeIcon
        case "/icon-192.png": data = smallIcon
        default: data = homeScreenIcon
        }
        guard let data else { return .error("No icon", status: 404) }
        return HTTPResponse(status: 200, contentType: "image/png", body: data)
    }

    /// The iPhone's Home Screen icon: iOS fills a see-through corner with
    /// black, so it gets the window's own dark behind it.
    private static let homeScreenIcon = iconPNG(side: 180, background: NSColor(calibratedWhite: 0.118, alpha: 1))
    /// An installed app on a computer, and the tab's icon: the app's own
    /// shape and margins, with nothing behind them, as in the Dock.
    private static let largeIcon = iconPNG(side: 512, background: nil)
    private static let smallIcon = iconPNG(side: 192, background: nil)

    /// Drawn at exactly `side` pixels, whatever the screen's scale: a browser
    /// checks the size a manifest declares against the picture it gets.
    private static func iconPNG(side: Int, background: NSColor?) -> Data? {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        bitmap.size = NSSize(width: side, height: side)
        let rect = NSRect(x: 0, y: 0, width: side, height: side)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        if let background {
            background.setFill()
            rect.fill()
        }
        NSApp.applicationIconImage.draw(in: rect)
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.representation(using: .png, properties: [:])
    }
}

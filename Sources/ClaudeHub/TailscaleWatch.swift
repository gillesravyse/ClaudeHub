import AppKit
import Combine
import SwiftUI
import UserNotifications

/// Keeps an eye on Tailscale while Remote Access is on.
///
/// A phone away from home, and the bridge, reach this Mac over Tailscale. With
/// Tailscale off they get no answer at all — the page just hangs — and nothing
/// on the Mac said so: after a macOS update Tailscale came back switched off,
/// and the first sign was a phone that could not connect.
final class TailscaleWatch: ObservableObject {
    static let shared = TailscaleWatch()

    struct Problem: Equatable {
        enum Fix { case turnOn, openApp }
        let title: String
        let fix: Fix
    }

    /// What is wrong with Tailscale; nil while it runs, and while Remote
    /// Access is off or Tailscale is not installed.
    @Published private(set) var problem: Problem?
    /// Tailscale's own words, when turning it on did not work.
    @Published private(set) var failure: String?
    @Published private(set) var turningOn = false
    /// Closed by hand. Stays closed until Tailscale has run again, for a Mac
    /// that keeps it off on purpose.
    @Published private(set) var dismissed = false

    private enum Reading: Equatable { case running, stopped, signedOut, starting, noAnswer }

    private let queue = DispatchQueue(label: "ClaudeHub.TailscaleWatch")
    private var timer: Timer?
    private var enabledWatch: AnyCancellable?
    private var wakeWatch: NSObjectProtocol?
    private var lastReading: Reading?
    private var notifiedAt: Date?

    private init() {}

    /// Called once, when Remote Access gets its stores.
    func start() {
        guard enabledWatch == nil else { return }
        // $enabled fires before the property changes: use the value it hands over.
        enabledWatch = RemoteAccess.shared.$enabled.removeDuplicates().sink { [weak self] on in
            self?.watch(on)
        }
        wakeWatch = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // The network needs a moment after waking before the answer means anything.
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { self?.check() }
        }
    }

    private func watch(_ on: Bool) {
        timer?.invalidate()
        timer = nil
        lastReading = nil
        guard on, FileManager.default.isExecutableFile(atPath: RemoteAccess.tailscaleCLI) else {
            problem = nil
            failure = nil
            return
        }
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in self?.check() }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        check()
    }

    /// Asks Tailscale how it is, off the main thread: the CLI can take a moment.
    func check() {
        guard timer != nil else { return }
        queue.async { [weak self] in
            let reading = Self.read()
            DispatchQueue.main.async { self?.take(reading) }
        }
    }

    private static func read() -> Reading {
        guard let output = RemoteAccess.runTailscale(["status", "--json"], timeout: 8, errors: false),
              let json = (try? JSONSerialization.jsonObject(with: output)) as? [String: Any],
              let state = json["BackendState"] as? String else { return .noAnswer }
        switch state {
        case "Running": return .running
        case "Stopped": return .stopped
        case "NeedsLogin", "NeedsMachineAuth": return .signedOut
        default: return .starting
        }
    }

    private func take(_ reading: Reading) {
        guard timer != nil else { return }
        defer { lastReading = reading }
        if reading == .running {
            problem = nil
            failure = nil
            dismissed = false
            return
        }
        // Off is a choice Tailscale reports at once. The rest can be a moment
        // of starting up — every wake and network change passes through it —
        // so only the same answer twice in a row counts.
        guard reading == .stopped || reading == lastReading else { return }
        let next: Problem
        switch reading {
        case .stopped: next = Problem(title: "Tailscale is off", fix: .turnOn)
        case .signedOut: next = Problem(title: "Tailscale is signed out", fix: .openApp)
        case .starting: next = Problem(title: "Tailscale is not connecting", fix: .openApp)
        case .noAnswer: next = Problem(title: "Tailscale is not running", fix: .openApp)
        case .running: return
        }
        let wasFine = problem == nil
        problem = next
        if wasFine, !dismissed { notify(next) }
    }

    /// Once when it goes wrong, not on every check: the sidebar line stays.
    private func notify(_ problem: Problem) {
        if let notifiedAt, Date().timeIntervalSince(notifiedAt) < 600 { return }
        notifiedAt = Date()
        let content = UNMutableNotificationContent()
        content.title = problem.title
        content.body = problem.fix == .turnOn
            ? "Your phone can't reach ClaudeHub over Tailscale. Turn it on from ClaudeHub's sidebar."
            : "Your phone can't reach ClaudeHub over Tailscale. Open Tailscale to fix it."
        let request = UNNotificationRequest(identifier: "tailscale-\(Date().timeIntervalSince1970)",
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    /// `tailscale up` with no flags: only switches it on, every setting stays.
    func turnOn() {
        guard !turningOn else { return }
        turningOn = true
        failure = nil
        queue.async { [weak self] in
            let said = RemoteAccess.runTailscale(["up"], timeout: 20)
                .flatMap { String(data: $0, encoding: .utf8) }?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // It answers before it has finished connecting.
            var reading = Self.read()
            for _ in 0..<10 where reading != .running {
                Thread.sleep(forTimeInterval: 1)
                reading = Self.read()
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.turningOn = false
                if reading != .running {
                    self.failure = said?.nonEmpty ?? "Tailscale did not come on. Open Tailscale to see why."
                }
                self.take(reading)
            }
        }
    }

    func openApp() {
        let ids = ["io.tailscale.ipn.macsys", "io.tailscale.ipn.macos"]
        if let url = ids.lazy.compactMap({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }).first {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.check() }
    }

    func dismiss() { dismissed = true }
}

/// The sidebar's line while Tailscale is down and Remote Access is on.
struct TailscaleWarning: View {
    @ObservedObject private var watch = TailscaleWatch.shared

    var body: some View {
        if let problem = watch.problem, !watch.dismissed {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color.orange)
                    .font(.system(size: 12))
                VStack(alignment: .leading, spacing: 2) {
                    Text(problem.title)
                        .font(.caption.weight(.semibold))
                    Text(watch.failure ?? "Your phone can't reach ClaudeHub.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                if watch.turningOn {
                    ProgressView().controlSize(.small)
                } else {
                    Button(problem.fix == .turnOn ? "Turn On" : "Open") {
                        if problem.fix == .turnOn { watch.turnOn() } else { watch.openApp() }
                    }
                    .controlSize(.small)
                    .clickable()
                    .help(problem.fix == .turnOn
                          ? "Runs `tailscale up`: switches Tailscale on, every setting stays."
                          : "Opens the Tailscale app.")
                }
                Button {
                    watch.dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.borderless)
                .clickable()
                .help("Hide until Tailscale has run again")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.12))
        }
    }
}

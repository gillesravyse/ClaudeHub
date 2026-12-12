import SwiftUI
import CoreImage.CIFilterBuiltins

/// Claude → Remote Access…: turn it on, pair a phone with a QR code, and set
/// up notifications.
struct RemoteAccessView: View {
    @ObservedObject private var remote = RemoteAccess.shared
    @ObservedObject private var login = RemoteLogin.shared
    @State private var confirmCode = ""
    @State private var confirmFailed = false
    @State private var addresses: [RemoteAccess.Address] = []
    @State private var chosen: String?
    @State private var copied = false
    @State private var testSent = false
    @State private var pushTestSent = false
    /// What Tailscale said when asked to serve over HTTPS.
    @State private var serveAnswer: String?
    @State private var servingBusy = false

    private var address: RemoteAccess.Address? {
        addresses.first { $0.id == chosen } ?? addresses.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Toggle(isOn: $remote.enabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Allow remote access").font(.headline)
                    Text("Read and answer your sessions from your phone or another computer. "
                         + "They keep running on this Mac, on the accounts they run as here.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch)

            if remote.enabled {
                Text(remote.statusLine)
                    .font(.callout)
                    .foregroundStyle(remote.problem == nil ? Color.secondary : Color.red)
                pairing
                Toggle("Keep this Mac awake while remote access is on", isOn: $remote.keepAwake)
                    .help("Stops idle sleep. Closing the lid still sleeps the Mac unless a display is connected.")
                Toggle("Also allow this network, over plain HTTP", isOn: $remote.allowLocalNetwork)
                    .help("Off: only this Mac, Tailscale and the bridge. On someone else's Wi-Fi, plain HTTP shows "
                          + "the pairing code and the session to anyone listening.")
                    .onChange(of: remote.allowLocalNetwork) { _, _ in reload() }
                Divider()
                twoStep
                publicBridge
            }

            Divider()
            notifications
        }
        .padding(20)
        .frame(width: 540)
        .onAppear(perform: reload)
        .onChange(of: remote.enabled) { _, _ in reload() }
    }

    @ViewBuilder
    private var pairing: some View {
        if let address {
            let link = remote.pairingURL(for: address)
            HStack(alignment: .top, spacing: 18) {
                if let code = Self.qrCode(for: link) {
                    Image(nsImage: code)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 168, height: 168)
                        .padding(8)
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                VStack(alignment: .leading, spacing: 10) {
                    Picker("Address", selection: Binding(
                        get: { address.id },
                        set: { chosen = $0 })) {
                        ForEach(addresses) { item in
                            Text("\(item.host) — \(item.kind)").tag(item.id)
                        }
                    }
                    .labelsHidden()
                    Text("Scan the code with your phone's camera. On an iPhone, then choose "
                         + "Share → Add to Home Screen, so it opens like an app.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if !addresses.contains(where: { $0.kind.hasPrefix("Tailscale") }) {
                        Text("Away from home, this only works with Tailscale on this Mac and the phone.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if !addresses.contains(where: \.isSecure) {
                        httpsSetup
                    }
                    HStack {
                        Button(copied ? "Copied" : "Copy Link") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(link, forType: .string)
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
                        }
                        Button("New Code") { remote.newPairingCode() }
                            .help("Every device paired before has to scan the new code.")
                    }
                }
            }
        } else {
            Text("This Mac is not on a network right now.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    /// The second lock: a code from an authenticator, asked once per device.
    @ViewBuilder
    private var twoStep: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Two-step login").font(.headline)
            if let uri = login.pendingURI, let secret = login.pendingSecretText {
                Text("Scan this with your authenticator (the iPhone's Passwords app works), "
                     + "then enter the code it shows to confirm.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(alignment: .top, spacing: 16) {
                    if let code = Self.qrCode(for: uri) {
                        Image(nsImage: code).interpolation(.none).resizable()
                            .frame(width: 140, height: 140).padding(6)
                            .background(Color.white).clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text(secret).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        HStack {
                            TextField("123456", text: $confirmCode)
                                .textFieldStyle(.roundedBorder).frame(width: 90)
                                .onSubmit(confirm)
                            Button("Confirm", action: confirm)
                            Button("Cancel") { login.cancelSetup(); confirmCode = "" }
                        }
                        if confirmFailed {
                            Text("That code does not match. Check the time on both devices.")
                                .font(.callout).foregroundStyle(.red)
                        }
                    }
                }
            } else if login.isEnabled {
                Text("On. Every device other than this Mac enters a code once, then stays signed in "
                     + "for 30 days. \(login.sessionCount) signed in now.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Sign Out All Devices") { login.signOutEverywhere() }
                    Button("Turn Off…") {
                        let alert = NSAlert()
                        alert.messageText = "Turn off two-step login?"
                        alert.informativeText = "The pairing code alone will be enough again, and the public bridge shuts."
                        alert.addButton(withTitle: "Turn Off")
                        alert.addButton(withTitle: "Cancel")
                        if alert.runModal() == .alertFirstButtonReturn { login.disable() }
                    }
                }
            } else {
                Text("Off. Turn it on before using the public bridge: it stays shut without it.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Set Up…") { confirmCode = ""; confirmFailed = false; login.beginSetup() }
            }
        }
    }

    private func confirm() {
        confirmFailed = !login.confirmSetup(code: confirmCode)
        if !confirmFailed { confirmCode = "" }
    }

    /// The public address the bridge on your own server answers on.
    private var publicBridge: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Public bridge").font(.headline)
            Text("If a server of yours passes an HTTPS address on to this Mac (with the header "
                 + "X-ClaudeHub-Bridge: 1), enter it here. It then shows up first among the addresses.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("https://bridge.example.com", text: $remote.publicURL)
                .textFieldStyle(.roundedBorder)
                .onSubmit(reload)
        }
    }

    /// Notifications need the page on HTTPS; Tailscale Serve gives it one,
    /// with a certificate, on this tailnet only.
    @ViewBuilder
    private var httpsSetup: some View {
        Button(servingBusy ? "Asking Tailscale…" : "Turn On HTTPS for Notifications") {
            servingBusy = true
            DispatchQueue.global().async {
                let answer = RemoteAccess.serveOverHTTPS()
                DispatchQueue.main.async {
                    serveAnswer = answer
                    servingBusy = false
                    reload()
                }
            }
        }
        .disabled(servingBusy)
        .help("Runs `tailscale serve --bg 7861`: an https://….ts.net address for this Mac, on your tailnet only.")
        if let serveAnswer, !addresses.contains(where: \.isSecure) {
            let link = serveAnswer.split(whereSeparator: \.isWhitespace).map(String.init)
                .first { $0.hasPrefix("https://login.tailscale.com") }
            Text(link == nil ? serveAnswer : "Tailscale first needs you to allow Serve for your tailnet.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if let link, let url = URL(string: link) {
                Link("Allow It in Tailscale", destination: url)
            }
        }
    }

    private var notifications: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Notifications on your phone").font(.headline)
            Text("Open ClaudeHub from your Home Screen, paired through the HTTPS address, and tap the "
                 + "bell. While you are away from this Mac, the phone hears when a session finishes or "
                 + "needs an answer, even with the app closed.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(Self.devices(RemotePush.shared.subscriptions.count))
                    .font(.callout)
                Spacer()
                Button(pushTestSent ? "Sent" : "Send Test") {
                    remote.sendTestPush()
                    pushTestSent = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { pushTestSent = false }
                }
                .disabled(!RemotePush.shared.hasSubscribers)
            }
            Text("Or with ntfy").font(.subheadline).padding(.top, 6)
            Text("Install the free ntfy app, subscribe to a topic only you know, and enter it here. "
                 + "While you are away from this Mac, your phone hears when a session finishes "
                 + "or needs an answer. Only the session's name is sent, through ntfy.sh — or "
                 + "your own server, if you enter its full address.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                TextField("Topic, e.g. claudehub-7f3k9q2x", text: $remote.ntfyTopic)
                    .textFieldStyle(.roundedBorder)
                Button(testSent ? "Sent" : "Send Test") {
                    remote.sendTestNotification()
                    testSent = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { testSent = false }
                }
                .disabled(remote.ntfyTarget == nil)
            }
        }
    }

    private static func devices(_ count: Int) -> String {
        switch count {
        case 0: return "No device has turned notifications on yet."
        case 1: return "1 device gets notifications."
        default: return "\(count) devices get notifications."
        }
    }

    /// Off the main thread: asking Tailscale what it serves runs its CLI.
    private func reload() {
        DispatchQueue.global().async {
            let found = RemoteAccess.addresses()
            DispatchQueue.main.async {
                addresses = found
                if let chosen, found.contains(where: { $0.id == chosen }) { return }
                chosen = found.first?.id
            }
        }
    }

    private static func qrCode(for text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else {
            return nil
        }
        let representation = NSCIImageRep(ciImage: output)
        let image = NSImage(size: representation.size)
        image.addRepresentation(representation)
        return image
    }
}

import AppKit
import SwiftUI

struct OutlineHost: NSViewRepresentable {
    let controller: BrowserController
    func makeNSView(context: Context) -> NSScrollView { controller.scrollView }
    func updateNSView(_ nsView: NSScrollView, context: Context) {}
}

struct BrowserView: View {
    @ObservedObject private var app = AppModel.shared
    @ObservedObject private var browser = BrowserController.shared
    @ObservedObject private var transfers = TransferManager.shared
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @AppStorage(PrefKey.searchEnabled) private var searchEnabled = true
    @AppStorage(PrefKey.readOnly) private var readOnly = false

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                OutlineHost(controller: browser)
                    .opacity(app.isConnected ? (offline ? 0.4 : 1) : 0)   // grayed out while the server is offline
                    .saturation(offline ? 0 : 1)
                    .animation(.easeInOut(duration: 0.2), value: offline)
                if !app.isConnected { placeholder }
            }
            Divider()
            statusBar
        }
        .frame(minWidth: 640, minHeight: 360)
        .background(WindowAccessor { window in
            // No title text in the bar: the connection status sits there instead.
            // (The title is kept for the Window menu and Mission Control.)
            window.titleVisibility = .hidden
            SplashController.shared.registerBrowserWindow(window)
        })
        .navigationTitle("nasse-browser")
        .toolbar { toolbar }
        .onChange(of: app.connectionID) { browser.resetAndLoad() }
        .onChange(of: app.connection) { _, new in
            if new != .connected { browser.clear() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .nasseShowTransfers)) { _ in
            let visible = NSApp.windows.contains { $0.identifier?.rawValue.hasPrefix("transfers") == true && $0.isVisible }
            if !visible { openWindow(id: "transfers") }
        }
        .onAppear {
            if app.connection == .notConfigured && !app.settings.isComplete {
                if UserDefaults.standard.bool(forKey: PrefKey.askedToImport) {
                    openSettings()
                } else {
                    SettingsTransfer.askAtFirstStart { openSettings() }
                }
            }
            browser.loadIfNeeded()
        }
    }

    /// Connected, but the server isn't answering right now (the app keeps trying by itself).
    private var offline: Bool {
        app.isConnected && (!app.serverReachable || transfers.waitingForConnection)
    }

    @ViewBuilder private var placeholder: some View {
        switch app.connection {
        case .notConfigured:
            ContentUnavailableView {
                Label("No Server Configured", systemImage: "externaldrive.badge.questionmark")
            } description: {
                Text("Enter your server address and login in Settings.")
            } actions: {
                Button("Open Settings…") { openSettings() }
                Button("Import Settings…") { SettingsTransfer.chooseAndImport { openSettings() } }
            }
        case .connecting:
            Color.clear   // the splash window shows the progress
        case .failed(let message):
            ContentUnavailableView {
                Label("Can’t Connect", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message).textSelection(.enabled)
            } actions: {
                HStack {
                    Button("Try Again") { Task { await app.connect() } }
                    Button("Settings…") { openSettings() }
                }
            }
        case .disconnected:
            ContentUnavailableView {
                Label("Disconnected", systemImage: "bolt.horizontal.circle")
            } description: {
                Text("You disconnected from \(app.settings.displayName). nasse-browser doesn’t reconnect by itself until you connect again.")
            } actions: {
                Button("Connect") { Task { await app.connect() } }
            }
        case .connected:
            EmptyView()
        }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
            if browser.isLoading {
                ProgressView().controlSize(.mini)
            }
            if transfers.waitingForConnection {
                Text("Connection to the server lost. Transfers resume automatically when it’s back.")
                    .foregroundStyle(.red).lineLimit(1)
            } else if app.isConnected && !app.serverReachable {
                Text("The server isn’t answering. Checking again every few seconds…")
                    .foregroundStyle(.red).lineLimit(1)
            } else if let err = browser.errorText {
                Text(err).foregroundStyle(.red).lineLimit(1).truncationMode(.tail).help(err)
            } else {
                Text(browser.statusText).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            if readOnly {
                ReadOnlyIndicator()
            }
            if !transfers.activeSummary.isEmpty {
                Button {
                    openWindow(id: "transfers")
                } label: {
                    Text("\(transfers.activeSummary) · " + (transfers.onlyVerifying ? "verifying…" : Fmt.speed(transfers.totalSpeed)))
                }
                .buttonStyle(.link)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .frame(height: 26)
    }

    private var statusColor: Color {
        if transfers.waitingForConnection || (app.isConnected && !app.serverReachable) { return .red }
        return switch app.connection {
        case .connected: .green
        case .connecting: .orange
        case .failed: .red
        case .notConfigured, .disconnected: .gray
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            ConnectionStatusPill()
        }
        // (.primaryAction would sit on the left, next to the status, on macOS.)
        ToolbarItem(placement: .automatic) { Spacer() }
        if searchEnabled {
            ToolbarItem(placement: .automatic) {
                ToolbarSearchField(browser: browser)
                    .frame(width: 220)
                    .disabled(!app.isConnected)
            }
        }
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.fixed)     // the buttons get their own background, apart from the search field's
        }
        ToolbarItemGroup(placement: .automatic) {
            Button { browser.refreshAll() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .help("Refresh (⌘R)")
                .disabled(!app.isConnected)
            Button { Task { await app.reconnect() } } label: { Label("Reconnect", systemImage: "bolt.horizontal.circle") }
                .help("Reconnect to the server (⇧⌘R)")
                .disabled(!app.canReconnect)
            Button { openWindow(id: "transfers") } label: {
                Label("Transfers", systemImage: "arrow.up.arrow.down.circle")
                    .overlay(alignment: .topTrailing) {
                        let active = transfers.activeCount + transfers.streamCount
                        if active > 0 {
                            Text("\(active)")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4)
                                .background(Capsule().fill(.red))
                                .offset(x: 6, y: -4)
                        }
                    }
            }
            .help("Show Transfers (⌥⌘L)")
            Button { openSettings() } label: { Label("Settings", systemImage: "gearshape") }
                .help("Settings (⌘,)")
        }
    }
}

/// "Read-only" in the status bar. Pointing at it explains what the mode does.
struct ReadOnlyIndicator: View {
    @State private var showInfo = false

    var body: some View {
        Label("Read-only", systemImage: "lock.fill")
            .foregroundStyle(.orange)
            .contentShape(Rectangle())
            .onHover { showInfo = $0 }
            .accessibilityHint(Self.info)
            .overlay(alignment: .bottomTrailing) {
                if showInfo {
                    bubble
                        .offset(y: -26)            // just above the status bar
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.12).delay(showInfo ? 0.25 : 0), value: showInfo)
    }

    private static let info = "Files on the server can’t be deleted, renamed, moved, copied or replaced, and folders "
        + "can’t be created. You can still download, and upload new files after confirming."

    private var bubble: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Read-only mode is on").fontWeight(.semibold)
            Text(Self.info).foregroundStyle(.secondary)
            Text("Turn it off in Settings → Browser.").foregroundStyle(.secondary)
        }
        .foregroundStyle(Color.primary)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .padding(10)
        .frame(width: 290, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .windowBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor)))
        .shadow(color: .black.opacity(0.25), radius: 8, y: 2)
    }
}

/// Live server status in the middle of the toolbar: dot + server + response time. Click for details.
struct ConnectionStatusPill: View {
    @ObservedObject private var app = AppModel.shared
    @ObservedObject private var transfers = TransferManager.shared
    @ObservedObject private var vpn = VPNManager.shared
    @ObservedObject private var sharing = SynologySharing.shared
    @State private var showDetails = false

    var body: some View {
        Button { showDetails.toggle() } label: {
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 8, height: 8)
                if vpn.isUp {
                    Image(systemName: "lock.shield.fill")
                        .foregroundStyle(.green)
                        .help("Connected through the VPN")
                }
                Text(label)
                    .lineLimit(1)
                    .monospacedDigit()
            }
            .font(.callout)
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
        }
        .buttonStyle(.plain)
        .help("Server connection: click for details")
        .popover(isPresented: $showDetails, arrowEdge: .bottom) {
            details.onAppear {           // asks now, so the status is current
                sharing.refreshSharedItems()
                app.refreshStorage()
            }
        }
    }

    private var unreachable: Bool {
        app.isConnected && (!app.serverReachable || transfers.waitingForConnection)
    }

    private var color: Color {
        if app.connection == .disconnected { return .gray }
        if unreachable { return .red }
        if vpn.problem { return .orange }
        return switch app.connection {
        case .connected: .green
        case .connecting: .yellow
        case .failed: .red
        case .notConfigured, .disconnected: .gray
        }
    }

    private var label: String {
        let name = app.settings.accountName       // "topi @ Nasse"
        if unreachable { return "\(name) · offline" }
        switch app.connection {
        case .connected:
            return "\(name) · online"
        case .connecting: return "Connecting to \(app.settings.displayName)…"
        case .failed: return "\(name) · not connected"
        case .notConfigured: return "No server"
        case .disconnected: return "\(name) · disconnected"
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            if vpn.enabled || vpn.state != .off {
                vpnSection
                Divider()
            }
            serverSection
            if showsDrive {
                Divider()
                driveSection
            }
        }
        .padding(14)
        .frame(width: 360, alignment: .leading)
    }

    private var serverSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            title("Server: " + stateText) { Circle().fill(color).frame(width: 10, height: 10) }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 4) {
                row("Server", app.settings.isComplete ? app.settings.url : "—")
                row("User", app.settings.username.isEmpty ? "—" : app.settings.username)
                if let s = app.storage { row("Quota", "\(Fmt.bytes(s.used)) / \(Fmt.bytes(s.total)) used") }
                row("Response time", app.serverBusy ? "slow (busy with transfers)" : app.latencyMs.map { "\($0) ms" } ?? "—")
                row("Last checked", app.lastHealthCheck.map { Self.relative.localizedString(for: $0, relativeTo: Date()) } ?? "—")
                row("rclone", app.rcloneVersion.isEmpty ? "—" : app.rcloneVersion)
                if case .failed(let msg) = app.connection { row("Error", msg) }
            }
            .font(.callout)
        }
    }

    private var vpnColor: Color {
        switch vpn.state {
        case .connected: .green
        case .notNeeded, .off: .gray
        case .connecting, .reconnecting: .yellow
        case .failed, .disconnected: .red
        }
    }

    private var vpnSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            title("VPN: " + vpn.stateText) {
                Image(systemName: vpn.isUp ? "lock.shield.fill" : "lock.shield").foregroundStyle(vpnColor)
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 4) {
                row("Config", vpn.configName.isEmpty ? "—" : vpn.configName)
                row("VPN address", vpn.localIP ?? "—")
                row("VPN server", vpn.server ?? (UserDefaults.standard.string(forKey: PrefKey.vpnRemotes).flatMap { $0.isEmpty ? nil : $0 } ?? "—"))
                if vpn.isUp {
                    row("Traffic", "↓ \(Fmt.bytesFixed(vpn.bytesIn))   ↑ \(Fmt.bytesFixed(vpn.bytesOut))")
                    row("Connected", vpn.connectedSince.map { Self.relative.localizedString(for: $0, relativeTo: Date()) } ?? "—")
                }
            }
            .font(.callout)
        }
    }

    // MARK: Synology Drive

    /// Not for other servers, or when it's turned off in Settings.
    private var showsDrive: Bool {
        app.settings.isComplete && sharing.isEnabled && sharing.status != .notSynology
    }

    private var driveState: (text: String, color: Color) {
        if unreachable { return ("Not responding (offline)", .red) }
        guard app.isConnected else { return app.connection == .connecting ? ("Connecting…", .yellow) : ("Not connected", .gray) }
        switch sharing.status {
        case .unknown, .checking: return ("Connecting…", .yellow)
        case .unreachable: return ("DSM isn’t answering", .red)
        case .synology(drive: false): return ("Not installed or running", .orange)
        case .synology(drive: true):
            if sharing.sharedItemsProblem != nil { return ("Not connected", .orange) }
            if sharing.isNotAnswering { return ("DSM isn’t answering", .red) }
            return sharing.isLoggedIn ? ("Connected", .green) : ("Logging in…", .yellow)
        case .notSynology: return ("Not a Synology NAS", .gray)
        }
    }

    private var loginText: String {
        if sharing.isLoggedIn { return "Logged in" }
        if sharing.twoFactor == .codeNeeded { return "Waiting for a 2-factor code" }
        if sharing.isLoginRefused { return "Refused" }
        return driveState.text == "Logging in…" ? "Logging in…" : "Not logged in"
    }

    private var twoFactorText: String {
        switch sharing.twoFactor {
        case .unknown: "—"
        case .notNeeded: "Not used"
        case .codeNeeded: "Code needed"
        case .remembered: "This Mac is remembered"
        case .accepted: "Code accepted, asked again next time"
        }
    }

    private var driveSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            title("Synology Drive: " + driveState.text) { Circle().fill(driveState.color).frame(width: 10, height: 10) }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 4) {
                row("DSM", sharing.lanURL?.absoluteString ?? "—")
                if let url = sharing.publicAddress {
                    row("Public address") {
                        Link(url.absoluteString, destination: url)
                            .help("Open Synology Drive’s public address in your web browser")
                    }
                }
                row("User", sharing.username.isEmpty ? "—" : sharing.username)
                row("Login", loginText)
                row("2-factor login", twoFactorText)
                if sharing.isLoggedIn {
                    let links = sharing.sharedItems.values.filter { $0 }.count
                    row("Shared", "\(sharing.sharedItems.count) item\(sharing.sharedItems.count == 1 ? "" : "s"), \(links) with a public link")
                }
                if let problem = sharing.sharedItemsProblem { row("Error", problem) }
            }
            .font(.callout)
        }
    }

    private var stateText: String {
        if unreachable { return "Server not responding (offline)" }
        return switch app.connection {
        case .connected: "Connected"
        case .connecting: "Connecting…"
        case .failed: "Not connected"
        case .notConfigured: "No server configured"
        case .disconnected: "Disconnected"
        }
    }

    private func title(_ text: String, @ViewBuilder icon: () -> some View) -> some View {
        HStack(spacing: 8) {
            icon().frame(width: 14)
            Text(text).font(.headline).lineLimit(2)
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        row(k) { Text(v).textSelection(.enabled).lineLimit(4).fixedSize(horizontal: false, vertical: true) }
    }

    private func row(_ k: String, @ViewBuilder _ value: () -> some View) -> some View {
        GridRow {
            // The same width in every section, so the values line up from top to bottom.
            Text(k).foregroundStyle(.secondary).lineLimit(1).frame(width: 92, alignment: .trailing)
            value()
        }
    }

    private static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return f
    }()
}

/// Always-visible search field in the toolbar. Typing filters the opened folders by name
/// (typing in the list starts here too); Return searches the whole server (Deep Search);
/// ↓ moves to the list; Esc clears the filter.
struct ToolbarSearchField: NSViewRepresentable {
    @ObservedObject var browser: BrowserController
    @Environment(\.openWindow) private var openWindow

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.font = .preferredFont(forTextStyle: .callout)     // the same size as the connection status
        field.placeholderString = "Filter · Return: Deep Search"
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.changed(_:))
        field.toolTip = "Filter the opened folders by name (⌘F). Return searches the whole server (Deep Search, ⇧⌘F). ↓ moves to the list, Esc clears."
        (field.cell as? NSSearchFieldCell)?.sendsActionOnEndEditing = false
        browser.searchField = field
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != browser.searchText && field.currentEditor() == nil {
            field.stringValue = browser.searchText
        }
        browser.searchField = field
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: ToolbarSearchField
        init(_ parent: ToolbarSearchField) { self.parent = parent }

        @objc func changed(_ field: NSSearchField) {
            if parent.browser.searchText != field.stringValue { parent.browser.searchText = field.stringValue }
        }

        func controlTextDidChange(_ note: Notification) {
            if let field = note.object as? NSSearchField { changed(field) }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            let browser = parent.browser
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                // Return searches the whole server, not just the opened folders.
                let q = browser.searchText.trimmingCharacters(in: .whitespaces)
                if !q.isEmpty { DeepSearch.shared.start(q) }
                parent.openWindow(id: "search")
                return true
            case #selector(NSResponder.moveDown(_:)):
                browser.focusOutline(selectFirstMatch: true)
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                browser.endSearch()
                return true
            default:
                return false
            }
        }
    }
}

/// The standard About window, with a line about who made the app.
@MainActor
enum AboutPanel {
    static func show() {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style,
        ]
        let credits = NSMutableAttributedString(string: "made with love, by ", attributes: base)
        credits.append(NSAttributedString(string: "lagipallero", attributes: base.merging(
            [.link: URL(string: "https://github.com/lagipallero")!]) { $1 }))
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
        NSApp.activate()
    }
}

struct BrowserCommands: Commands {
    @ObservedObject var browser = BrowserController.shared
    @ObservedObject var sharing = SynologySharing.shared
    @ObservedObject var app = AppModel.shared
    @AppStorage(PrefKey.searchEnabled) var searchEnabled = true
    @AppStorage(PrefKey.readOnly) var readOnly = false
    @AppStorage(PrefKey.showLinkSymbols) var showLinkSymbols = true
    @AppStorage(PrefKey.showHidden) var showHidden = false
    @Environment(\.openWindow) var openWindow
    @Environment(\.openSettings) var openSettings

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About nasse-browser") { AboutPanel.show() }
            Button("Check for Updates…") { Updater.shared.check() }
        }
        CommandGroup(before: .systemServices) {       // right below Settings…
            Button("Import Settings…") { SettingsTransfer.chooseAndImport { openSettings() } }
            Button("Export Settings…") { SettingsTransfer.export() }
            Divider()
        }
        CommandGroup(after: .newItem) {
            Button("New Folder") { browser.newFolder() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(!app.isConnected || readOnly)
            Button("Upload Files…") { browser.chooseAndUpload() }
                .keyboardShortcut("u")
                .disabled(!app.isConnected)
            Divider()
            Button("Download") { browser.downloadSelection() }
                .keyboardShortcut("d")
                .disabled(!app.isConnected || !browser.hasSelection)
            Button("Download To…") { browser.downloadSelectionTo() }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(!app.isConnected || !browser.hasSelection)
            if sharing.isSynology {
                Button("Share…") { browser.shareSelection() }
                    .disabled(!app.isConnected || browser.selectionCount != 1)
            }
            Divider()
            Button("Rename") { browser.beginRename() }
                .disabled(!app.isConnected || browser.selectionCount != 1 || readOnly)
            Button("Delete…") { browser.deleteSelection() }
                .disabled(!app.isConnected || !browser.hasSelection || readOnly)
        }
        CommandGroup(after: .toolbar) {
            Button("Search") { browser.toggleSearch() }
                .keyboardShortcut("f")
                .disabled(!app.isConnected || !searchEnabled)
            Button("Deep Search…") { openWindow(id: "search") }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(!app.isConnected || !searchEnabled)
            Divider()
            Button("Expand Selected Folder and Subfolders") { browser.expandSelectedFolder() }
                .disabled(!app.isConnected || !browser.isFolderSelected)
            Button("Collapse Selected Folder and Subfolders") { browser.collapseSelectedFolder() }
                .disabled(!app.isConnected || !browser.isFolderSelected)
            Button("Expand All Folders") { browser.expandTree(nil) }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                .disabled(!app.isConnected)
            Button("Collapse All Folders") { browser.collapseTree(nil) }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                .disabled(!app.isConnected)
            Divider()
            Button("Refresh") { browser.refreshAll() }
                .keyboardShortcut("r")
                .disabled(!app.isConnected)
            Button("Reconnect") { Task { await app.reconnect() } }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!app.canReconnect)
            Divider()
            Toggle("Show Hidden Items", isOn: $showHidden)
                .keyboardShortcut(".", modifiers: [.command, .shift])      // as in Finder
            if sharing.isSynology {
                Toggle("Show Link Symbols on Shared Items", isOn: $showLinkSymbols)
            }
            Divider()
        }
    }
}

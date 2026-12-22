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
            ZStack(alignment: .topTrailing) {
                OutlineHost(controller: browser)
                    .opacity(app.isConnected ? 1 : 0)
                if !app.isConnected { placeholder }
                if browser.isSearching && app.isConnected {
                    SearchBox(browser: browser)
                        .padding(.top, 34)      // just below the column headers
                        .padding(.trailing, 16)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .animation(.easeOut(duration: 0.15), value: browser.isSearching)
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
            if app.connection == .notConfigured && !app.settings.isComplete { openSettings() }
            browser.loadIfNeeded()
        }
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
                Label("Read-only", systemImage: "lock.fill")
                    .foregroundStyle(.orange)
                    .help("Read-only mode: every change to the server asks for confirmation (Settings → Browser)")
            }
            if transfers.activeCount > 0 {
                Button {
                    openWindow(id: "transfers")
                } label: {
                    Text("\(transfers.activeCount) transfer\(transfers.activeCount == 1 ? "" : "s") · \(Fmt.speed(transfers.totalSpeed))")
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
        case .notConfigured: .gray
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            ConnectionStatusPill()
            Button { browser.refreshAll() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .help("Refresh (⌘R)")
                .disabled(!app.isConnected)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if searchEnabled {
                Button {
                    // Carry over what was typed in the list filter, if anything.
                    let q = browser.searchText.trimmingCharacters(in: .whitespaces)
                    if !q.isEmpty { DeepSearch.shared.start(q) }
                    openWindow(id: "search")
                } label: {
                    Label("Deep Search", systemImage: "magnifyingglass")
                }
                .help("Deep Search the whole server (⇧⌘F). To filter the list, just start typing in it (⌘F).")
                .disabled(!app.isConnected)
            }
            Button { browser.newFolder() } label: { Label("New Folder", systemImage: "folder.badge.plus") }
                .help("New Folder (⇧⌘N)")
                .disabled(!app.isConnected)
            Button { browser.deleteSelection() } label: { Label("Delete", systemImage: "trash") }
                .help("Delete selection (⌘⌫)")
                .disabled(!app.isConnected || !browser.hasSelection)
            Button { openWindow(id: "transfers") } label: {
                Label("Transfers", systemImage: "arrow.up.arrow.down.circle")
                    .overlay(alignment: .topTrailing) {
                        if transfers.activeCount > 0 {
                            Text("\(transfers.activeCount)")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4)
                                .background(Capsule().fill(.red))
                                .offset(x: 6, y: -4)
                        }
                    }
            }
            .help("Show Transfers (⌥⌘L)")
        }
    }
}

/// Live server status in the middle of the toolbar: dot + server + response time. Click for details.
struct ConnectionStatusPill: View {
    @ObservedObject private var app = AppModel.shared
    @ObservedObject private var transfers = TransferManager.shared
    @ObservedObject private var vpn = VPNManager.shared
    @Environment(\.openSettings) private var openSettings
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
        .popover(isPresented: $showDetails, arrowEdge: .bottom) { details }
    }

    /// " · ↓ 4,20 MB/s ↑ 1,10 MB/s" while anything is downloading or uploading.
    private var speeds: String {
        guard transfers.transferringData else { return "" }
        return " · ↓ \(Fmt.speedFixed(transfers.downloadSpeed))  ↑ \(Fmt.speedFixed(transfers.uploadSpeed))"
    }

    private var unreachable: Bool {
        app.isConnected && (!app.serverReachable || transfers.waitingForConnection)
    }

    private var color: Color {
        if unreachable { return .red }
        if vpn.problem { return .orange }
        return switch app.connection {
        case .connected: .green
        case .connecting: .yellow
        case .failed: .red
        case .notConfigured: .gray
        }
    }

    private var label: String {
        let host = app.settings.displayName
        if unreachable { return "\(host) · offline" }
        switch app.connection {
        case .connected:
            if let ms = app.latencyMs { return "\(host) · \(ms) ms" + speeds }
            return "\(host) · connected"
        case .connecting: return "Connecting to \(host)…"
        case .failed: return "\(host) · not connected"
        case .notConfigured: return "No server"
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            if vpn.enabled || vpn.state != .off {
                vpnSection
                Divider()
            }
            HStack(spacing: 8) {
                Circle().fill(color).frame(width: 10, height: 10)
                Text("Server: " + stateText).font(.headline)
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 4) {
                row("Server", app.settings.isComplete ? app.settings.url : "—")
                row("User", app.settings.username.isEmpty ? "—" : app.settings.username)
                row("Response time", app.latencyMs.map { "\($0) ms" } ?? "—")
                row("Download speed", Fmt.speedFixed(transfers.downloadSpeed))
                row("Upload speed", Fmt.speedFixed(transfers.uploadSpeed))
                row("Last checked", app.lastHealthCheck.map { Self.relative.localizedString(for: $0, relativeTo: Date()) } ?? "—")
                row("rclone", app.rcloneVersion.isEmpty ? "—" : app.rcloneVersion)
                if case .failed(let msg) = app.connection { row("Error", msg) }
            }
            .font(.callout)
            Text("Checked every 5 seconds; no answer within 6 seconds counts as offline.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Reconnect") {
                    showDetails = false
                    Task { await app.connect() }
                }
                .disabled(!app.settings.isComplete || app.connection == .connecting)
                Button("Settings…") {
                    showDetails = false
                    openSettings()
                }
            }
        }
        .padding(14)
        .frame(width: 360, alignment: .leading)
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
            HStack(spacing: 8) {
                Image(systemName: vpn.isUp ? "lock.shield.fill" : "lock.shield")
                    .foregroundStyle(vpnColor)
                Text("VPN: " + vpn.stateText).font(.headline).lineLimit(2)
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
            HStack {
                if vpn.isUp {
                    Button("Disconnect VPN") { vpn.disconnect() }
                } else {
                    Button("Connect VPN") {
                        showDetails = false
                        Task { await app.connect() }
                    }
                    .disabled(!vpn.enabled)
                }
            }
        }
    }

    private var stateText: String {
        if unreachable { return "Server not responding (offline)" }
        return switch app.connection {
        case .connected: "Connected"
        case .connecting: "Connecting…"
        case .failed: "Not connected"
        case .notConfigured: "No server configured"
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(v).textSelection(.enabled).lineLimit(3)
        }
    }

    private static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return f
    }()
}

/// Small floating search field that filters the browser by name. Opens when you start typing in the list.
struct SearchBox: View {
    @ObservedObject var browser: BrowserController
    @FocusState private var focused: Bool
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Filter by name", text: $browser.searchText)
                .textFieldStyle(.plain)
                .frame(width: 190)
                .focused($focused)
                .onSubmit {
                    // Return searches the whole server, not just the opened folders.
                    let q = browser.searchText.trimmingCharacters(in: .whitespaces)
                    guard !q.isEmpty else { return }
                    DeepSearch.shared.start(q)
                    openWindow(id: "search")
                }
                .onKeyPress(.downArrow) {
                    browser.focusOutline(selectFirstMatch: true)
                    return .handled
                }
                .onExitCommand { browser.endSearch() }
            Button { browser.endSearch() } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Close search (Esc). Press Return to search the whole server.")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
        .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
        .onAppear(perform: takeFocus)
        .onChange(of: browser.searchFocusRequest) { takeFocus() }
    }

    /// Focus the field with the cursor after the typed text (focusing normally selects it all,
    /// so the next keystroke would replace the first character).
    private func takeFocus() {
        focused = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            if let editor = NSApp.keyWindow?.firstResponder as? NSTextView {
                editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
            }
        }
    }
}

struct BrowserCommands: Commands {
    @ObservedObject var browser = BrowserController.shared
    @ObservedObject var app = AppModel.shared
    @AppStorage(PrefKey.searchEnabled) var searchEnabled = true
    @Environment(\.openWindow) var openWindow

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("New Folder") { browser.newFolder() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(!app.isConnected)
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
            Divider()
            Button("Rename") { browser.beginRename() }
                .disabled(!app.isConnected || browser.selectionCount != 1)
            Button("Delete…") { browser.deleteSelection() }
                .disabled(!app.isConnected || !browser.hasSelection)
        }
        CommandGroup(after: .toolbar) {
            Button("Quick Search") { browser.toggleSearch() }
                .keyboardShortcut("f")
                .disabled(!app.isConnected || !searchEnabled)
            Button("Deep Search…") { openWindow(id: "search") }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(!app.isConnected || !searchEnabled)
            Button("Expand All Folders") { browser.expandTree(nil) }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                .disabled(!app.isConnected)
            Button("Collapse All Folders") { browser.collapseTree(nil) }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                .disabled(!app.isConnected)
            Button("Refresh") { browser.refreshAll() }
                .keyboardShortcut("r")
                .disabled(!app.isConnected)
            Divider()
        }
    }
}

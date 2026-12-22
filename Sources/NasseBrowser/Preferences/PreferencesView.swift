import AppKit
import SwiftUI
import UniformTypeIdentifiers

// Each tab is a plain stack sized to its content (no scrolling list), so the Settings
// window grows to fit whichever tab is selected.

struct PreferencesView: View {
    var body: some View {
        TabView {
            ServerPreferences()
                .tabItem { Label("Server", systemImage: "externaldrive.connected.to.line.below") }
            BrowserPreferences()
                .tabItem { Label("Browser", systemImage: "list.bullet.indent") }
            TransferPreferences()
                .tabItem { Label("Transfers", systemImage: "arrow.up.arrow.down") }
        }
    }
}

/// Title, boxed content and an optional explanation underneath.
private struct PrefSection<Content: View>: View {
    let title: String
    var footer: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            GroupBox {
                VStack(alignment: .leading, spacing: 10) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            if let footer {
                Text(footer)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Lays a tab out at a fixed width and its natural height.
private struct PrefPage<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 18) { content }
            .padding(20)
            .frame(width: 560, alignment: .topLeading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private func fieldLabel(_ text: String) -> some View {
    Text(text).gridColumnAlignment(.trailing)
}

// MARK: - Server

struct ServerPreferences: View {
    @ObservedObject private var app = AppModel.shared
    @Environment(\.openWindow) private var openWindow
    @State private var draft = ServerSettings()
    @State private var password = ""
    @State private var loaded = false

    var body: some View {
        PrefPage {
            PrefSection(title: "Connection", footer: draft.isComplete ? "Connects to \(previewURL)" : nil) {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 10) {
                    GridRow {
                        fieldLabel("Nickname")
                        TextField("Nickname", text: $draft.nickname, prompt: Text("optional, e.g. Home NAS"))
                            .labelsHidden()
                            .help("Shown in the browser window instead of the address")
                    }
                    GridRow {
                        fieldLabel("Protocol")
                        Picker("Protocol", selection: $draft.scheme) {
                            Text("HTTP").tag("http")
                            Text("HTTPS").tag("https")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 160)
                    }
                    GridRow {
                        fieldLabel("Server address")
                        TextField("Server address", text: $draft.host, prompt: Text("192.168.1.20 or nas.local"))
                            .labelsHidden()
                    }
                    GridRow {
                        fieldLabel("Port")
                        TextField("Port", text: $draft.port,
                                  prompt: Text(draft.scheme == "https" ? "443 (Synology: 5006)" : "80 (Synology: 5005)"))
                            .labelsHidden()
                            .frame(width: 200)
                    }
                    GridRow {
                        fieldLabel("WebDAV path")
                        TextField("WebDAV path", text: $draft.path, prompt: Text("optional, e.g. /webdav"))
                            .labelsHidden()
                    }
                    GridRow {
                        fieldLabel("Server type")
                        Picker("Server type", selection: $draft.vendor) {
                            ForEach(ServerSettings.vendors, id: \.id) { v in
                                Text(v.label).tag(v.id)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
            }

            PrefSection(title: "Login") {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 10) {
                    GridRow {
                        fieldLabel("Username")
                        TextField("Username", text: $draft.username, prompt: Text("optional")).labelsHidden()
                    }
                    GridRow {
                        fieldLabel("Password")
                        SecureField("Password", text: $password, prompt: Text("stored in your Keychain")).labelsHidden()
                    }
                }
            }

            PrefSection(title: "Security",
                        footer: "Turn on if your NAS uses HTTPS with its own certificate. Only do this on a network you trust.") {
                Toggle("Allow self-signed certificates", isOn: $draft.allowSelfSigned)
                    .disabled(draft.scheme != "https")
            }

            HStack(alignment: .firstTextBaseline) {
                statusView
                Spacer()
                Button("Revert") { load() }
                    .disabled(!isDirty)
                Button("Save & Connect") {
                    app.save(draft, password: password)
                    closeAndShowBrowser()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!draft.isComplete || app.connection == .connecting)
            }
        }
        .onAppear { if !loaded { load() } }
    }

    /// Closes Settings and brings the browser window forward; the connection result shows there.
    private func closeAndShowBrowser() {
        let settingsWindow = NSApp.keyWindow
        openWindow(id: "browser")
        settingsWindow?.close()
        NSApp.activate()
    }

    private var previewURL: String {
        var s = draft
        s.normalize()
        return s.url
    }

    private var isDirty: Bool {
        var s = draft
        s.normalize()
        return s != app.settings
    }

    private func load() {
        draft = app.settings
        password = Keychain.readPassword()
        loaded = true
    }

    @ViewBuilder private var statusView: some View {
        switch app.connection {
        case .notConfigured:
            Label("Not configured", systemImage: "circle.dashed").foregroundStyle(.secondary)
        case .connecting:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Connecting…").foregroundStyle(.secondary)
            }
        case .connected:
            Label("Connected to \(app.settings.displayName)", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed(let msg):
            Label(msg, systemImage: "xmark.octagon.fill")
                .foregroundStyle(.red)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }
}

// MARK: - Browser

struct BrowserPreferences: View {
    @AppStorage(PrefKey.hideEnabled) private var hideEnabled = true
    @AppStorage(PrefKey.hidePatterns) private var patterns = NameFilter.defaultPatterns
    @AppStorage(PrefKey.searchEnabled) private var searchEnabled = true
    @AppStorage(PrefKey.readOnly) private var readOnly = false
    @AppStorage(PrefKey.openWith) private var openWith = ""

    var body: some View {
        PrefPage {
            PrefSection(title: "Safety",
                        footer: "Separately confirm every write to the server: uploads, moves and copies, renames, new folders and deletions. Downloading, streaming and browsing are not affected.") {
                Toggle("Read-only mode", isOn: $readOnly)
            }

            PrefSection(title: "Opening files", footer: openFooter) {
                HStack {
                    Picker("Open files with", selection: $openWith) {
                        Text(OpenWith.vlcURL == nil ? "VLC (not installed)" : "VLC").tag("")
                        if let custom = customApp {
                            Text(OpenWith.displayName(of: custom)).tag(custom.path)
                        }
                        Divider()
                        Text("System default app").tag(OpenWith.defaultChoice)
                    }
                    .fixedSize()
                    Button("Choose App…", action: chooseApp)
                }
            }

            PrefSection(title: "Hidden items",
                        footer: "Comma-separated patterns: * matches any text, ? one character. The default “.*, #*” hides names that start with a dot or a hashtag, such as .DS_Store or #recycle. Add “@*” to hide Synology’s @eaDir folders. Hidden items are only hidden from view; they still move, upload and download with their folders.") {
                Toggle("Hide files and folders matching:", isOn: $hideEnabled)
                TextField("Name patterns", text: $patterns, prompt: Text(NameFilter.defaultPatterns))
                    .labelsHidden()
                    .disabled(!hideEnabled)
                    .font(.body.monospaced())
            }

            PrefSection(title: "Search",
                        footer: "Quick search: start typing in the file list (or press ⌘F) to filter the opened folders by name; press Return to Deep Search the whole NAS. When quick search is off, typing jumps to the first item whose name starts with what you type, as in Finder.") {
                Toggle("Enable quick search", isOn: $searchEnabled)
            }
        }
    }

    /// A chosen app other than VLC, if one is set and still exists.
    private var customApp: URL? {
        guard !openWith.isEmpty, openWith != OpenWith.defaultChoice,
              FileManager.default.fileExists(atPath: openWith) else { return nil }
        let url = URL(fileURLWithPath: openWith)
        return url == OpenWith.vlcURL ? nil : url
    }

    private var openFooter: String {
        if openWith == OpenWith.defaultChoice {
            return "“Open” downloads the file to a temporary folder and opens it with the app macOS uses for its type. Changes you make there are not saved back to the NAS."
        }
        return "The app gets a stream URL, so videos play and seek without downloading first (works with VLC, IINA, mpv, QuickTime Player and other media players). “Open with Default App” is also in the right-click menu."
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.canChooseDirectories = false
        panel.prompt = "Choose"
        panel.message = "Choose the app that opens files from the NAS"
        if panel.runModal() == .OK, let url = panel.url {
            openWith = url == OpenWith.vlcURL ? "" : url.path
        }
    }
}

// MARK: - Transfers

struct TransferPreferences: View {
    @AppStorage(PrefKey.downloadFolder) private var downloadFolder = ""
    @AppStorage(PrefKey.transfers) private var concurrent = 4
    @AppStorage(PrefKey.autoShowTransfers) private var autoShow = true
    @AppStorage(PrefKey.hideMoves) private var hideMoves = false

    var body: some View {
        PrefPage {
            PrefSection(title: "Downloads") {
                HStack {
                    Text("Save downloads to")
                    Text((AppModel.shared.downloadFolder.path as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Choose…", action: chooseFolder)
                }
            }
            PrefSection(title: "Transfers") {
                Stepper(value: $concurrent, in: 1...16) {
                    Text("Parallel file transfers: \(concurrent)")
                }
                .onChange(of: concurrent) {
                    Task { try? await AppModel.shared.applyTransferSettings() }
                }
                Toggle("Show the Transfers window when a transfer starts", isOn: $autoShow)
                Toggle("Hide move and rename operations", isOn: $hideMoves)
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = AppModel.shared.downloadFolder
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url {
            downloadFolder = url.path
        }
    }
}

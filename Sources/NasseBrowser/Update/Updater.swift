import AppKit
import SwiftUI

/// "Check for Updates…": finds the latest release on GitHub, and downloads and installs it when asked.
@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()

    enum State: Equatable {
        case checking
        case upToDate
        case available(AppRelease)
        case downloading(AppRelease, Int64)
        case installing(AppRelease)
        case failed(String)
    }

    @Published private(set) var state: State = .checking
    /// Set once the new version is in place: quitting then doesn't ask anything.
    private(set) var isRelaunching = false
    private var task: Task<Void, Never>?
    private var window: NSWindow?

    static var currentVersion: AppVersion {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).flatMap(AppVersion.init) ?? AppVersion("0")!
    }

    private init() {}

    // MARK: Checking

    func check() {
        showWindow()
        switch state {
        case .downloading, .installing: return           // already on it
        default: break
        }
        task?.cancel()
        state = .checking
        task = Task {
            do {
                var request = URLRequest(url: AppRelease.latest, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
                request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 200 else {
                    throw UpdateError(status == 403 || status == 429
                        ? "GitHub doesn’t answer more requests from your network right now. Try again in an hour."
                        : "GitHub didn’t answer as expected (HTTP \(status)).")
                }
                let release = try AppRelease(json: data)
                guard !Task.isCancelled else { return }
                let isNew = release.version > Self.currentVersion
                AppLog.shared.add(.info, .app, "Checked for updates: the latest version is \(release.version), this is \(Self.currentVersion)")
                state = isNew ? .available(release) : .upToDate
            } catch {
                fail("Couldn’t check for updates", error)
            }
        }
    }

    private func fail(_ what: String, _ error: Error) {
        guard !Task.isCancelled else { return }
        AppLog.shared.add(.error, .app, "\(what): \(error.localizedDescription)")
        state = .failed("\(what). \(error.localizedDescription)")
    }

    // MARK: Installing

    func install(_ release: AppRelease) {
        guard case .available = state else { return }
        let app = Bundle.main.bundleURL
        if let obstacle = UpdatePackage.obstacle(for: app) {
            state = .failed(obstacle)
            return
        }
        state = .downloading(release, 0)
        AppLog.shared.add(.info, .app, "Downloading version \(release.version)")
        task = Task {
            var folder: URL?
            var keepFolder = false
            defer { if let folder, !keepFolder { try? FileManager.default.removeItem(at: folder) } }
            do {
                // On the app's own disk, so that putting the new version in place is a quick move.
                let f = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
                folder = f
                let zip = f.appendingPathComponent("update.zip")
                try await UpdateDownload.run(release.download, to: zip) { bytes in
                    Task { @MainActor in
                        if case .downloading = Updater.shared.state { Updater.shared.state = .downloading(release, bytes) }
                    }
                }
                try Task.checkCancellation()
                state = .installing(release)
                let current = Self.currentVersion
                let new = try await Task.detached {
                    try UpdatePackage.unpack(zip, release: release, newerThan: current, into: f)
                }.value

                guard confirmStoppingTransfers() else {
                    state = .available(release)
                    return
                }
                let old = try UpdatePackage.swap(app, with: new, keepingOldIn: f)
                do {
                    try UpdatePackage.relaunchAfterQuit(app, old: old, folder: f)
                } catch {
                    // Can't restart by itself: the new version is there the next time it's opened.
                    AppLog.shared.add(.warning, .app, "Couldn’t prepare the restart: \(error.localizedDescription)")
                }
                keepFolder = true
                AppLog.shared.add(.info, .app, "Installed version \(release.version); restarting")
                isRelaunching = true
                for w in NSApp.windows { w.attachedSheet?.preventsApplicationTerminationWhenModal = false }
                NSApp.terminate(nil)
            } catch {
                fail("Couldn’t install the update", error)
            }
        }
    }

    private func confirmStoppingTransfers() -> Bool {
        let active = TransferManager.shared.transfers.filter { $0.isActive && !$0.isStream && !$0.isPreview }.count
        guard active > 0 else { return true }
        let alert = NSAlert()
        alert.messageText = "\(active) transfer\(active == 1 ? " is" : "s are") still running."
        alert.informativeText = "Installing the update restarts nasse-browser and stops \(active == 1 ? "it" : "them"). Partially transferred files may be left behind."
        alert.addButton(withTitle: "Later")
        alert.addButton(withTitle: "Install Anyway")
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// Stops a check or download. (Once it's installing, it's a matter of seconds.)
    func cancel() {
        if case .installing = state { return }
        task?.cancel()
        task = nil
        state = .checking
        window?.close()
    }

    // MARK: Window

    private func showWindow() {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: UpdateView()))
            w.title = "Software Update"
            w.styleMask = [.titled]
            w.isReleasedWhenClosed = false
            w.isRestorable = false
            window = w
        }
        guard let window else { return }
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
    }
}

struct UpdateView: View {
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 56, height: 56)
            VStack(alignment: .leading, spacing: 10) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(20)
        .frame(width: 500)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var content: some View {
        switch updater.state {
        case .checking:
            Text("Checking for updates…").font(.headline)
            ProgressView().progressViewStyle(.linear)
            buttons { cancel("Cancel") }
        case .upToDate:
            Text("nasse-browser is up to date").font(.headline)
            Text("Version \(Updater.currentVersion.description) is the latest version.").foregroundStyle(.secondary)
            buttons { close("OK") }
        case .available(let r):
            Text("nasse-browser \(r.version.description) is available").font(.headline)
            Text("You have version \(Updater.currentVersion.description). The download is \(Fmt.bytes(r.size)).").foregroundStyle(.secondary)
            if !r.notes.isEmpty {
                ScrollView {
                    Text(Self.formatted(r.notes))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(10)
                }
                .frame(height: 220)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            }
            if let obstacle = UpdatePackage.obstacle(for: Bundle.main.bundleURL) {
                Text(obstacle).font(.callout).fixedSize(horizontal: false, vertical: true)
                buttons { cancel("Later"); downloadPage }
            } else {
                buttons {
                    cancel("Later")
                    Button("Install and Restart") { updater.install(r) }.keyboardShortcut(.defaultAction)
                }
            }
        case .downloading(let r, let bytes):
            Text("Downloading version \(r.version.description)…").font(.headline)
            ProgressView(value: Double(min(bytes, max(r.size, 1))), total: Double(max(r.size, 1)))
            Text("\(Fmt.bytes(bytes)) of \(Fmt.bytes(r.size))").foregroundStyle(.secondary).monospacedDigit()
            buttons { cancel("Cancel") }
        case .installing(let r):
            Text("Installing version \(r.version.description)…").font(.headline)
            ProgressView().progressViewStyle(.linear)
            Text("nasse-browser restarts by itself.").foregroundStyle(.secondary)
        case .failed(let message):
            Text("The update didn’t work").font(.headline)
            Text(message).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            buttons {
                downloadPage
                cancel("Close")
                Button("Try Again") { updater.check() }.keyboardShortcut(.defaultAction)
            }
        }
    }

    private func buttons<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        HStack { Spacer(); content() }.padding(.top, 4)
    }
    private func cancel(_ title: String) -> some View {
        Button(title) { updater.cancel() }.keyboardShortcut(.cancelAction)
    }
    private func close(_ title: String) -> some View {
        Button(title) { updater.cancel() }.keyboardShortcut(.defaultAction)
    }
    private var downloadPage: some View {
        Button("Open Download Page") { NSWorkspace.shared.open(AppRelease.page) }
    }

    /// The release notes' Markdown: headings, bullets, and bold, code and links within a line.
    static func formatted(_ notes: String) -> AttributedString {
        var out = AttributedString()
        for line in notes.components(separatedBy: "\n") {
            var text = line
            let level = line.prefix { $0 == "#" }.count
            if level > 0 { text = String(line.dropFirst(level)).trimmingCharacters(in: .whitespaces) }
            if text.hasPrefix("- ") || text.hasPrefix("* ") { text = "•  " + text.dropFirst(2) }
            var s = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
            if level > 0 { s.font = level <= 2 ? .headline : .body.bold() }
            out += s + AttributedString("\n")
        }
        return out
    }
}

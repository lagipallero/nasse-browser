import AppKit
import QuickLookUI

/// What the browser and Deep Search hand over to be previewed.
struct PreviewFile: Equatable {
    let path: String
    let name: String
    let isDir: Bool
    let size: Int64
    let modTime: Date?
}

/// Space-bar previews with Quick Look, as in Finder. The file is first downloaded to a temporary
/// folder, which is emptied when the app quits. While the preview is open, it follows the
/// selection in the list it was opened from.
@MainActor
final class PreviewController: NSObject {
    static let shared = PreviewController()

    enum Source { case browser, deepSearch }

    private final class Item: NSObject, QLPreviewItem {
        let previewItemURL: URL?        // nil: Quick Look shows that it's loading
        let previewItemTitle: String?
        init(url: URL?, title: String) {
            previewItemURL = url
            previewItemTitle = title
        }
    }

    private var item: Item?
    private var source = Source.browser
    /// The list the preview was opened from. It gets the arrow keys pressed in the preview.
    private weak var list: NSView?
    /// The file being downloaded to be shown next.
    private var pending: (file: PreviewFile, transfer: Transfer)?
    private var followTask: Task<Void, Never>?
    /// The file the open preview is about: shown, loading, or explained why not.
    private var current: PreviewFile?
    /// Files downloaded earlier, to show them again without another download.
    private var downloaded: [(file: PreviewFile, url: URL)] = []
    private var responders: [PreviewResponder] = []
    /// The preview was ready while another app was in front: it opens when the user comes back.
    private var openWhenActive = false

    override private init() {
        super.init()
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            // (A moment later, when the app has its main window back: Quick Look needs it.)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.openWhenActive else { return }
                    self.openPanel()
                }
            }
        }
    }

    private var visiblePanel: QLPreviewPanel? {
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible else { return nil }
        return panel
    }

    // MARK: Size limit

    nonisolated static let defaultLimitMB = 100
    nonisolated static let limitRangeMB = 1...1_000_000

    static func clampedLimit(_ mb: Int) -> Int { min(max(mb, limitRangeMB.lowerBound), limitRangeMB.upperBound) }
    static var limit: Int64 { Int64(clampedLimit(UserDefaults.standard.integer(forKey: PrefKey.previewLimitMB))) * 1_000_000 }

    /// Why a file can't be previewed, or nil if it can.
    private func refusal(_ file: PreviewFile) -> String? {
        if file.isDir { return "“\(file.name)” is a folder. Only files can be previewed." }
        if file.size < 0 { return "The server doesn’t say how large “\(file.name)” is, so it isn’t downloaded for a preview." }
        if file.size > Self.limit {
            return "“\(file.name)” is \(Fmt.bytes(file.size)). Files over \(Fmt.bytes(Self.limit)) aren’t downloaded for a preview.\n\n"
                + "You can change the limit in Settings → Browser."
        }
        return nil
    }

    // MARK: From the lists

    /// Space in a list: opens the preview, or closes it. While the file is still downloading,
    /// a second press cancels.
    func toggle(_ file: PreviewFile?, from source: Source, list: NSView?) {
        if let panel = visiblePanel {
            panel.orderOut(nil)
            cancelPending()
            return
        }
        if let pending, pending.file == file {
            cancelPending()
            return
        }
        guard let file else { return NSSound.beep() }
        self.source = source
        self.list = list
        open(file)
    }

    /// The selection changed: an open preview shows the newly selected file.
    func selectionChanged(to file: PreviewFile?, in source: Source) {
        // (Selecting a search result also selects it in the browser: only the preview's own list counts.)
        guard source == self.source else { return }
        guard let file else { return }
        followTask?.cancel()
        guard visiblePanel != nil else {
            // Moved on before the preview had opened: don't let it pop up later.
            if let current, current != file {
                cancelPending()
                openWhenActive = false
            }
            return
        }
        // The list also reports the selection when it reloads. Don't restart a video for that.
        if file == current { return }
        followTask = Task {
            // Don't download every file that is passed on the way with the arrow keys.
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, visiblePanel != nil else { return }
            open(file)
        }
    }

    // MARK: Opening

    private func open(_ file: PreviewFile) {
        if pending?.file == file { return }
        cancelPending()
        current = file
        if let text = refusal(file) {
            showNote(text, title: file.name)
            return
        }
        if let hit = downloaded.first(where: { $0.file == file }), FileManager.default.fileExists(atPath: hit.url.path) {
            show(hit.url, title: file.name)
            return
        }
        guard let dest = newTempFile(named: file.name) else {
            showNote("Could not create a temporary folder for the preview.", title: file.name)
            return
        }
        let transfer = TransferManager.shared.startPreviewDownload(remotePath: file.path, to: dest) { [weak self] ok, message in
            self?.downloadEnded(file, dest, ok: ok, message: message)
        }
        pending = (file, transfer)
        if visiblePanel != nil {
            show(nil, title: file.name)
        } else {
            // Not instantly there: open the panel now and let it say that it's loading, instead of
            // having it appear out of nowhere when the download is done.
            Task {
                try? await Task.sleep(nanoseconds: 300_000_000)
                if self.pending?.transfer === transfer && visiblePanel == nil { show(nil, title: file.name) }
            }
        }
    }

    private func downloadEnded(_ file: PreviewFile, _ url: URL, ok: Bool, message: String?) {
        let isCurrent = pending?.transfer.localURL == url
        // Without a pending file, this one was stopped in the Transfers window and resumed there.
        let wanted = isCurrent || pending == nil
        if isCurrent { pending = nil }
        if ok {
            downloaded.append((file, url))
            if wanted {
                current = file
                show(url, title: file.name)
            }
        } else if isCurrent {
            if let message {
                showNote("“\(file.name)” could not be downloaded.\n\n\(message)", title: file.name)
            } else {
                visiblePanel?.orderOut(nil)      // stopped in the Transfers window
            }
        }
    }

    private func cancelPending() {
        followTask?.cancel()
        openWhenActive = false
        guard let transfer = pending?.transfer else { return }
        pending = nil
        TransferManager.shared.cancelAndRemove(transfer)
    }

    private func show(_ url: URL?, title: String) {
        guard let panel = QLPreviewPanel.shared() else { return }
        item = Item(url: url, title: title)
        if panel.isVisible {
            panel.reloadData()
            panel.refreshCurrentPreviewItem()
        } else if NSApp.isActive {
            openPanel()
        } else {
            openWhenActive = true
        }
    }

    private func openPanel() {
        openWhenActive = false
        [list?.window, NSApp.mainWindow, NSApp.keyWindow].compactMap { $0 }.forEach(connect)
        QLPreviewPanel.shared()?.makeKeyAndOrderFront(nil)
    }

    /// Explains in the preview itself why there's nothing to see, so the arrow keys can go on from there.
    private func showNote(_ text: String, title: String) {
        guard let url = newTempFile(named: "Note.txt") else { return }
        try? Data(text.utf8).write(to: url)
        show(url, title: title)
    }

    // MARK: Temporary files

    private static var tempFolder: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("nasse-browser/Preview", isDirectory: true)
    }

    private func newTempFile(named name: String) -> URL? {
        let dir = Self.tempFolder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else { return nil }
        return dir.appendingPathComponent(name)
    }

    /// On quit, and at launch in case the app crashed.
    static func deleteTempFiles() {
        try? FileManager.default.removeItem(at: tempFolder)
    }

    // MARK: Quick Look panel

    /// Quick Look asks the responder chain of the active window who provides the preview. This adds
    /// the answer at the end of that chain (the lists are SwiftUI views, which can't answer).
    private func connect(_ window: NSWindow) {
        guard !(window is QLPreviewPanel), !responders.contains(where: { $0.window === window }) else { return }
        responders.removeAll { $0.window == nil }
        let responder = PreviewResponder()
        responder.window = window
        responder.nextResponder = window.nextResponder
        window.nextResponder = responder
        responders.append(responder)
    }

    fileprivate func begin(_ panel: QLPreviewPanel) {
        panel.dataSource = self
        panel.delegate = self
    }

    fileprivate func end(_ panel: QLPreviewPanel) {
        panel.dataSource = nil
        panel.delegate = nil
        DispatchQueue.main.async {
            // Closed, or another window took over that has nothing to preview.
            if panel.isVisible && panel.dataSource == nil { panel.orderOut(nil) }
            if !panel.isVisible {
                self.cancelPending()
                self.current = nil
            }
        }
    }
}

extension PreviewController: @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { item == nil ? 0 : 1 }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! { item }

    /// ↑ and ↓ in the preview move the selection in the list, as in Finder.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown, event.keyCode == 125 || event.keyCode == 126,
              let list, list.window != nil else { return false }
        list.keyDown(with: event)
        return true
    }
}

private final class PreviewResponder: NSResponder {
    weak var window: NSWindow?

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { PreviewController.shared.begin(panel) }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { PreviewController.shared.end(panel) }
    }
}

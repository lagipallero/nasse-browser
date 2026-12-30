import AppKit
import UniformTypeIdentifiers

/// A file or folder on the WebDAV server. Folder contents are loaded lazily.
final class RemoteItem: NSObject {
    var name: String
    var path: String
    let isDir: Bool
    var size: Int64
    var modTime: Date?
    weak var parent: RemoteItem?

    /// nil = not loaded yet.
    var children: [RemoteItem]?
    /// `children` minus hidden names and search non-matches: what the outline shows.
    var shown: [RemoteItem]?
    var isExpanded = false
    var loadToken = 0

    init(name: String, path: String, isDir: Bool, size: Int64, modTime: Date?, parent: RemoteItem?) {
        self.name = name
        self.path = path
        self.isDir = isDir
        self.size = size
        self.modTime = modTime
        self.parent = parent
    }

    static func makeRoot() -> RemoteItem {
        RemoteItem(name: "", path: "", isDir: true, size: -1, modTime: nil, parent: nil)
    }

    var isRoot: Bool { parent == nil && path.isEmpty }
}

extension NSPasteboard.PasteboardType {
    static let nasseRemoteItem = NSPasteboard.PasteboardType("local.nasse-browser.remote-item")
}

/// Drag source for a remote item. To Finder it is a file promise (dropping downloads the item);
/// inside the browser it carries the remote path so the drop becomes a server-side move/copy.
final class RemoteFilePromiseProvider: NSFilePromiseProvider {
    var remotePath = ""
    var itemName = ""
    var isDir = false

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        var types = super.writableTypes(for: pasteboard)
        types.append(.nasseRemoteItem)
        return types
    }

    override func writingOptions(forType type: NSPasteboard.PasteboardType,
                                 pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions {
        if type == .nasseRemoteItem { return [] }
        return super.writingOptions(forType: type, pasteboard: pasteboard)
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        if type == .nasseRemoteItem {
            return ["path": remotePath, "dir": isDir] as NSDictionary
        }
        return super.pasteboardPropertyList(forType: type)
    }
}

/// A name in the list, with a red dot at the end if the item is shared in Synology Drive.
final class NameCellView: NSTableCellView {
    /// Makes room for the dot.
    var nameTrailing: NSLayoutConstraint?
    private var dot: NSImageView?

    /// `state`: nil = not shared, true = has a public link, false = shared with certain people only.
    func setShared(_ state: Bool?) {
        nameTrailing?.constant = state == nil ? -2 : -16
        dot?.isHidden = state == nil
        guard let state else { return }
        let dot = dot ?? makeDot()
        dot.toolTip = state ? "Shared with a public link" : "Shared in Synology Drive"
        dot.setAccessibilityLabel(dot.toolTip)
    }

    private func makeDot() -> NSImageView {
        let v = NSImageView()
        v.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: "Shared")?
            .withSymbolConfiguration(.init(pointSize: 7, weight: .regular))
        v.contentTintColor = .systemRed
        v.translatesAutoresizingMaskIntoConstraints = false
        addSubview(v)
        NSLayoutConstraint.activate([v.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
                                     v.centerYAnchor.constraint(equalTo: centerYAnchor)])
        dot = v
        return v
    }
}

/// Outline view with Finder-like keyboard handling.
final class RemoteOutlineView: NSOutlineView {
    weak var controller: BrowserController?
    /// When a character was last typed to jump to a name (only while quick search is off).
    private var lastTyped: TimeInterval = 0

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch event.keyCode {
        case 36, 76: // Return / Enter → rename, as in Finder
            if selectedRowIndexes.count == 1 {
                controller?.beginRename()
                return
            }
        case 51 where flags.contains(.command), 117: // ⌘⌫ or forward delete
            controller?.deleteSelection()
            return
        case 125 where flags.contains(.command): // ⌘↓ → open (download)
            controller?.openSelection()
            return
        case 49 where flags.isDisjoint(with: [.command, .control, .option, .shift]): // Space → preview
            if event.timestamp - lastTyped < 1 {       // part of a name being typed
                lastTyped = event.timestamp
                break
            }
            if !event.isARepeat { controller?.previewSelection() }
            return
        case 53 where controller?.isSearching == true: // Esc closes the search
            controller?.endSearch()
            return
        default:
            // Typing a character opens the search box (instead of the default type-select).
            if !flags.contains(.command), !flags.contains(.control),
               let chars = event.characters, Self.startsSearch(chars) {
                if controller?.searchEnabled == true {
                    controller?.beginSearch(with: chars)
                    return
                }
                lastTyped = event.timestamp
            }
        }
        super.keyDown(with: event)
    }

    private static func startsSearch(_ chars: String) -> Bool {
        guard !chars.isEmpty, !chars.allSatisfy(\.isWhitespace) else { return false }
        return chars.unicodeScalars.allSatisfy { s in
            s.value >= 0x20 && s.value != 0x7F && !(0xF700...0xF8FF).contains(s.value)
        }
    }
}

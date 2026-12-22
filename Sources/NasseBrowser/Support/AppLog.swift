import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// In-memory log of server messages, rclone output and app errors, shown in the Log window.
@MainActor
final class AppLog: ObservableObject {
    static let shared = AppLog()

    enum Level: Int, Comparable {
        case info, warning, error
        static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }

        var label: String {
            switch self {
            case .info: "INFO"
            case .warning: "WARN"
            case .error: "ERROR"
            }
        }
    }

    enum Source: String {
        case app = "App"
        case server = "Server"
        case rclone = "rclone"
        case vpn = "VPN"
    }

    struct Entry: Identifiable {
        let id: Int
        let date: Date
        let level: Level
        let source: Source
        let message: String
    }

    @Published private(set) var entries: [Entry] = []
    private var nextID = 0
    private static let maxEntries = 5000

    /// The log is also appended to this file, so it survives restarts.
    static let fileURL: URL = ProcessInfo.processInfo.environment["NASSE_LOG_FILE"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/nasse-browser/nasse-browser.log")
    private let fileQueue = DispatchQueue(label: "nasse.log.file")
    private var fileHandle: FileHandle?

    private init() {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Keep it small: start over (keeping one old copy) once it passes 5 MB.
        if let size = (try? fm.attributesOfItem(atPath: Self.fileURL.path)[.size] as? NSNumber)?.intValue, size > 5_000_000 {
            let old = Self.fileURL.appendingPathExtension("old")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: Self.fileURL, to: old)
        }
        if !fm.fileExists(atPath: Self.fileURL.path) { fm.createFile(atPath: Self.fileURL.path, contents: nil) }
        fileHandle = try? FileHandle(forWritingTo: Self.fileURL)
        _ = try? fileHandle?.seekToEnd()
    }

    /// `date`: when it happened (rclone lines carry their own time); defaults to now.
    func add(_ level: Level, _ source: Source, _ message: String, date: Date = Date()) {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let entry = Entry(id: nextID, date: date, level: level, source: source, message: text)
        entries.append(entry)
        nextID += 1
        if entries.count > Self.maxEntries { entries.removeFirst(entries.count - Self.maxEntries) }
        let line = Self.text(of: [entry]) + "\n"
        let handle = fileHandle
        fileQueue.async { try? handle?.write(contentsOf: Data(line.utf8)) }
    }

    /// Logs from any thread.
    nonisolated static func log(_ level: Level, _ source: Source, _ message: String) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { AppLog.shared.add(level, source, message) }
        }
    }

    func clear() { entries.removeAll() }

    static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static let fullFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func text(of entries: [Entry]) -> String {
        entries.map { "\(fullFormatter.string(from: $0.date))  \($0.level.label.padding(toLength: 5, withPad: " ", startingAt: 0))  \($0.source.rawValue.padding(toLength: 6, withPad: " ", startingAt: 0))  \($0.message)" }
            .joined(separator: "\n")
    }
}

struct LogView: View {
    @ObservedObject private var log = AppLog.shared
    @State private var problemsOnly = false
    @State private var filterText = ""
    @State private var follow = true

    private var shown: [AppLog.Entry] {
        let q = filterText.trimmingCharacters(in: .whitespaces)
        return log.entries.filter { e in
            (!problemsOnly || e.level >= .warning) &&
            (q.isEmpty || e.message.localizedCaseInsensitiveContains(q) || e.source.rawValue.localizedCaseInsensitiveContains(q))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker("Show", selection: $problemsOnly) {
                    Text("Everything").tag(false)
                    Text("Warnings & Errors").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 250)
                TextField("Filter", text: $filterText)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 220)
                Spacer()
                Toggle("Follow", isOn: $follow)
                    .toggleStyle(.checkbox)
                    .help("Keep scrolled to the newest messages")
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(AppLog.text(of: shown), forType: .string)
                }
                .disabled(shown.isEmpty)
                Button("Save…", action: save)
                    .disabled(shown.isEmpty)
                Button("Clear") { log.clear() }
                    .disabled(log.entries.isEmpty)
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([AppLog.fileURL])
                } label: {
                    Image(systemName: "doc.text.magnifyingglass")
                }
                .help("Show the log file in Finder (\((AppLog.fileURL.path as NSString).abbreviatingWithTildeInPath))")
            }
            .padding(8)
            Divider()

            if shown.isEmpty {
                ContentUnavailableView("No Messages", systemImage: "text.alignleft",
                                       description: Text("Server messages, rclone output and app errors appear here."))
            } else {
                ScrollViewReader { proxy in
                    List(shown) { e in
                        LogRow(entry: e).id(e.id)
                    }
                    .listStyle(.plain)
                    .onAppear { scrollToEnd(proxy) }
                    .onChange(of: log.entries.last?.id) { if follow { scrollToEnd(proxy) } }
                }
            }
        }
        .frame(minWidth: 560, minHeight: 260)
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy) {
        if let last = shown.last { proxy.scrollTo(last.id, anchor: .bottom) }
    }

    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "nasse-browser log.txt"
        panel.allowedContentTypes = [.plainText]
        if panel.runModal() == .OK, let url = panel.url {
            try? AppLog.text(of: shown).write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

private struct LogRow: View {
    let entry: AppLog.Entry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(AppLog.timeFormatter.string(from: entry.date))
                .foregroundStyle(.secondary)
            Image(systemName: symbol)
                .foregroundStyle(color)
                .frame(width: 14)
            Text(entry.source.rawValue)
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .leading)
            Text(entry.message)
                .foregroundStyle(entry.level == .error ? Color.red : Color.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 11, design: .monospaced))
    }

    private var symbol: String {
        switch entry.level {
        case .info: "info.circle"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        }
    }

    private var color: Color {
        switch entry.level {
        case .info: .secondary
        case .warning: .orange
        case .error: .red
        }
    }
}

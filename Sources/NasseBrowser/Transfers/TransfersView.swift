import AppKit
import SwiftUI

struct TransfersView: View {
    @ObservedObject private var manager = TransferManager.shared
    @AppStorage(PrefKey.autoRemoveCompleted) private var autoRemove = false
    @AppStorage(PrefKey.hideMoves) private var hideMoves = false

    /// Moves and renames are left out when "Hide move and rename operations" is on.
    private var shown: [Transfer] {
        hideMoves ? manager.transfers.filter { $0.kind != .move } : manager.transfers
    }

    var body: some View {
        VStack(spacing: 0) {
            if shown.isEmpty {
                ContentUnavailableView("No Transfers",
                                       systemImage: "arrow.up.arrow.down.circle",
                                       description: Text("Uploads, downloads, moves and streams show up here."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)     // keeps the bar below as low as with a list
            } else {
                ScrollViewReader { list in
                    List {
                        ForEach(shown) { t in
                            TransferRow(transfer: t)
                                .listRowSeparator(.visible)
                        }
                    }
                    .listStyle(.inset(alternatesRowBackgrounds: true))
                    // New transfers are added at the top: show them. (Not when one is removed.)
                    .onChange(of: shown.map(\.id)) { old, new in
                        guard let first = new.first, first != old.first, new.count >= old.count else { return }
                        withAnimation { list.scrollTo(first, anchor: .top) }
                    }
                }
            }
            Divider()
            HStack {
                Toggle("Remove completed automatically", isOn: $autoRemove)
                    .toggleStyle(.checkbox)
                    .onChange(of: autoRemove) { _, on in if on { manager.removeCompleted() } }
                Spacer()
                Text(summary)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                if active > 1 {
                    Button("Stop All") { manager.cancelAll() }
                }
                Button("Clear") { manager.clearFinished() }
                    .disabled(!shown.contains { !$0.isActive })
            }
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .frame(minWidth: 500, minHeight: 220)
    }

    private var active: Int { manager.activeCount + manager.streamCount }

    private var summary: String {
        if manager.waitingForConnection { return "Waiting for connection…" }
        if active > 0 {
            return "\(active) active · " + (manager.onlyVerifying ? "Verifying…" : Fmt.speedFixed(manager.totalSpeed))
        }
        return ""
    }
}

struct TransferRow: View {
    @ObservedObject var transfer: Transfer

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                Image(nsImage: FileTypeInfo.icon(name: transfer.name, isDir: transfer.isFolder))
                    .resizable()
                    .frame(width: 32, height: 32)
                Image(systemName: transfer.isPreview ? "eye.circle.fill" : transfer.kind.symbol)
                    .font(.system(size: 13))
                    .foregroundStyle(.white, badgeColor)
                    .offset(x: 3, y: 3)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(transfer.name)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(transfer.source)  →  \(transfer.destination)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help("\(transfer.source) → \(transfer.destination)")
                if transfer.isActive {
                    if transfer.isStream {
                        StreamBar()
                    } else if let f = transfer.fraction {
                        ProgressView(value: f).controlSize(.small)
                    } else {
                        ProgressView().progressViewStyle(.linear).controlSize(.small)
                    }
                }
                Text(detail)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(detailColor)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 4)
            trailingButton
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private var trailingButton: some View {
        if transfer.canResume {
            HStack(spacing: 6) {
                Button { TransferManager.shared.resume(transfer) } label: {
                    Image(systemName: "arrow.clockwise.circle.fill").font(.title3)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Color.accentColor)
                .help(transfer.isStream ? "Open in \(transfer.destination) again"
                      : transfer.isHTTP ? "Resume where it stopped" : "Resume (files already transferred are skipped)")
                Button { TransferManager.shared.remove(transfer) } label: {
                    Image(systemName: "minus.circle").font(.title3)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.tertiary)
                .help("Remove from list")
            }
        } else if transfer.isActive {
            VStack(spacing: 6) {
                Button { TransferManager.shared.cancel(transfer) } label: {
                    Image(systemName: "xmark.circle.fill").font(.title3)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help(transfer.isStream ? "End the stream" : transfer.status == .verifying ? "Stop verifying (everything is copied)" : "Stop")
                if transfer.status != .verifying {
                    Button { TransferManager.shared.restart(transfer) } label: {
                        Image(systemName: "arrow.clockwise.circle.fill").font(.title3)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Color.accentColor)
                    .help(restartHelp)
                }
            }
        } else if transfer.status == .completed, transfer.kind == .download, !transfer.isPreview, let url = transfer.localURL {
            Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                Image(systemName: "magnifyingglass.circle.fill").font(.title3)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("Show in Finder")
        } else {
            Button { TransferManager.shared.remove(transfer) } label: {
                Image(systemName: "minus.circle").font(.title3)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.tertiary)
            .help("Remove from list")
        }
    }

    private var restartHelp: String {
        if transfer.isStream { return "Reset the stream (\(transfer.destination) reconnects and continues where it was)" }
        if transfer.status == .waiting { return "Try to resume now" }
        if transfer.isHTTP { return "Reset the connection and continue from where it is" }
        if transfer.kind == .upload && !transfer.isFolder {
            return "Reset the connection and resume (the file is uploaded again from the beginning)"
        }
        return "Reset the connection and resume (files already transferred are skipped)"
    }

    private var badgeColor: Color {
        switch transfer.status {
        case .failed: .red
        case .cancelled: .gray
        case .waiting: .orange
        case .completed where transfer.needsAttention: .orange
        case .running where transfer.isStream: StreamBar.color
        default: .accentColor
        }
    }

    private var detailColor: Color {
        if case .failed = transfer.status { return .red }
        if transfer.status == .waiting || (transfer.status == .completed && transfer.needsAttention) || (transfer.isRunning && transfer.interrupted) { return .orange }
        return .secondary
    }

    /// Streams have no total to count towards: show whether the player is reading, and how much it got.
    private var streamDetail: String {
        let amount = transfer.bytes > 0 ? " · \(Fmt.bytesFixed(transfer.bytes))" : ""
        switch transfer.status {
        case .running where transfer.interrupted:
            return "Connection to the server lost" + amount
        case .running where transfer.connections == 0:
            return "Waiting for \(transfer.destination)…" + amount
        case .running, .waiting, .verifying:
            return "Streaming" + amount + " · \(Fmt.speedFixed(transfer.speed))"
        case .completed:
            return "Finished" + amount + " · continues if \(transfer.destination) plays it again"
        case .cancelled:
            return "Ended" + amount
        case .failed(let message):
            return "Failed: \(message)"
        }
    }

    /// "Opening for preview in 5s". The other states read like those of a normal download.
    private var previewDetail: String? {
        switch transfer.status {
        case .running:
            var s = "Opening for preview"
            if let eta = transfer.eta, transfer.speed > 0 { s += " in \(Fmt.duration(max(1, eta)))" } else { s += "…" }
            if transfer.totalBytes > 0 {
                s += " · \(Fmt.bytesFixed(transfer.bytes)) of \(Fmt.bytesFixed(transfer.totalBytes))"
            }
            if transfer.speed > 0 { s += " · \(Fmt.speedFixed(transfer.speed))" }
            return s
        case .completed:
            return "Opened for preview · \(Fmt.bytesFixed(transfer.totalBytes)) · deleted when you quit nasse-browser"
        default:
            return nil
        }
    }

    private var detail: String {
        if transfer.isStream { return streamDetail }
        if transfer.isPreview, let s = previewDetail { return s }
        switch transfer.status {
        case .running:
            var parts: [String] = []
            if transfer.totalBytes > 0 {
                parts.append("\(Fmt.bytesFixed(transfer.bytes)) of \(Fmt.bytesFixed(transfer.totalBytes))")
            } else {
                parts.append(transfer.kind == .move ? "Moving…" : transfer.lookingForMissing ? "Looking for missing files…" : "Preparing…")
            }
            if transfer.speed > 0 { parts.append(Fmt.speedFixed(transfer.speed)) }
            if let eta = transfer.eta, eta > 0 { parts.append("\(Fmt.durationFixed(Double(eta))) left") }
            if transfer.isFolder, transfer.filesTotal > 0 {
                parts.append("\(transfer.filesDone) of \(transfer.filesTotal) files")
            }
            if transfer.attempts > 1 {
                parts.append(transfer.kind == .upload && !transfer.isFolder ? "restarted" : "resumed")
            }
            var s = parts.joined(separator: " · ")
            if transfer.isFolder, let cur = transfer.currentFile { s += "\n" + cur }
            return s
        case .waiting:
            return "Connection lost. Resumes automatically when the server is reachable."
                + (transfer.bytes > 0 ? " (\(Fmt.bytesFixed(transfer.bytes)) done)" : "")
        case .verifying:
            if transfer.checkingList { return "Verifying… · Checking that all files " + (transfer.addsOnly ? "are there" : "were copied") }
            var s = "Verifying…"
            if transfer.isFolder, transfer.filesToVerify > 0 {
                s += " · \(transfer.verifiedFiles) of \(transfer.filesToVerify) files"
                if let cur = transfer.currentFile { s += "\n" + cur }
            } else if transfer.totalBytes > 0 {
                s += " · \(Fmt.bytesFixed(transfer.totalBytes)) copied"
            }
            return s
        case .completed:
            let elapsed = (transfer.copied ?? transfer.finished ?? Date()).timeIntervalSince(transfer.started)
            var s = transfer.kind == .move ? "Moved" : "Done"
            if transfer.totalBytes > 0 { s += " · \(Fmt.bytesFixed(transfer.totalBytes))" }
            if transfer.isFolder, transfer.filesTotal > 0 { s += " · \(transfer.filesTotal) file\(transfer.filesTotal == 1 ? "" : "s")" }
            s += " in \(Fmt.durationFixed(elapsed))"
            if transfer.totalBytes > 0, elapsed > 0 {
                s += " · \(Fmt.speedFixed(Double(transfer.totalBytes) / elapsed)) average"
            }
            if transfer.isComplete { s += transfer.addsOnly ? " · all files are there" : " · all files copied" }
            if transfer.isVerified { s += transfer.isComplete ? " and verified" : " · verified" }
            if transfer.skippedLinks > 0 {
                s += "\n\(transfer.skippedLinks) symbolic link\(transfer.skippedLinks == 1 ? "" : "s") "
                    + (transfer.kind == .download ? "in the folder on this Mac skipped" : transfer.skippedLinks == 1 ? "wasn’t copied" : "weren’t copied")
            }
            if let first = transfer.leftOut.first {
                let n = transfer.leftOut.count
                s += n == 1 ? "\n“\(first)” wasn’t copied: another file’s name looks the same, and a Mac can’t have both."
                    : "\n\(n.formatted()) files weren’t copied, e.g. “\(first)”: other files’ names look the same, and a Mac can’t have both."
            }
            if let first = transfer.existingDiffer.first {
                let n = transfer.existingDiffer.count
                s += n == 1 ? "\n“\(first)” was there already and is different. It was left alone."
                    : "\n\(n.formatted()) files were there already and are different, e.g. “\(first)”. They were left alone."
            }
            if let why = transfer.notVerified { s += "\nNot verified: \(why)" }
            return s
        case .cancelled:
            return "Stopped" + (transfer.bytes > 0 ? " after \(Fmt.bytesFixed(transfer.bytes))" : "") + " · can be resumed"
        case .failed(let message):
            return "Failed: \(message)"
        }
    }
}

/// The bar of a stream: a yellow light that keeps moving. It shows activity, not progress,
/// so a stream doesn't look like a regular file transfer.
struct StreamBar: View {
    static let color = Color.yellow

    var body: some View {
        MovingLight()
            .frame(height: 5)
            .padding(.vertical, 2)
            .accessibilityLabel("Streaming")
    }

    /// Core Animation moves the light, which costs the app no CPU time during a long film.
    private struct MovingLight: NSViewRepresentable {
        func makeNSView(context: Context) -> LightView { LightView() }
        func updateNSView(_ view: LightView, context: Context) {}
    }

    private final class LightView: NSView {
        private let light = CAGradientLayer()

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            layer?.masksToBounds = true
            layer?.backgroundColor = NSColor.systemYellow.withAlphaComponent(0.25).cgColor
            let clear = NSColor.systemYellow.withAlphaComponent(0).cgColor
            light.colors = [clear, NSColor.systemYellow.cgColor, clear]
            light.startPoint = CGPoint(x: 0, y: 0.5)
            light.endPoint = CGPoint(x: 1, y: 0.5)
            layer?.addSublayer(light)
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        override func layout() {
            super.layout()
            layer?.cornerRadius = bounds.height / 2
            animate()
        }

        /// Layers lose their animations when the row leaves the window.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            animate()
        }

        private func animate() {
            guard window != nil, bounds.width > 0 else { return }
            let width = bounds.width * 0.4
            if light.animation(forKey: "move") != nil && light.frame.width == width { return }    // keep it going
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            light.frame = CGRect(x: -width, y: 0, width: width, height: bounds.height)
            CATransaction.commit()
            let move = CABasicAnimation(keyPath: "position.x")
            move.fromValue = -width / 2
            move.toValue = bounds.width + width / 2
            move.duration = 1.8
            move.repeatCount = .infinity
            move.isRemovedOnCompletion = false
            light.add(move, forKey: "move")
        }
    }
}

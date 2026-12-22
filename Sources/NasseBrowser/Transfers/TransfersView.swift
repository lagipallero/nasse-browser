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
                                       description: Text("Uploads, downloads and moves show up here."))
            } else {
                List {
                    ForEach(shown) { t in
                        TransferRow(transfer: t)
                            .listRowSeparator(.visible)
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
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
                if manager.activeCount > 1 {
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

    private var summary: String {
        if manager.waitingForConnection { return "Waiting for connection…" }
        if manager.activeCount > 0 {
            return "\(manager.activeCount) active · \(Fmt.speedFixed(manager.totalSpeed))"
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
                Image(systemName: transfer.kind.symbol)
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
                    if let f = transfer.fraction {
                        ProgressView(value: f).controlSize(.small)
                    } else {
                        ProgressView().progressViewStyle(.linear).controlSize(.small)
                    }
                }
                Text(detail)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(detailColor)
                    .lineLimit(2)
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
                .help(transfer.isHTTP ? "Resume where it stopped" : "Resume (files already transferred are skipped)")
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
                .help("Stop")
                Button { TransferManager.shared.restart(transfer) } label: {
                    Image(systemName: "arrow.clockwise.circle.fill").font(.title3)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Color.accentColor)
                .help(restartHelp)
            }
        } else if transfer.status == .completed, transfer.kind == .download, let url = transfer.localURL {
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
        default: .accentColor
        }
    }

    private var detailColor: Color {
        if case .failed = transfer.status { return .red }
        if transfer.status == .waiting { return .orange }
        return .secondary
    }

    private var detail: String {
        switch transfer.status {
        case .running:
            var parts: [String] = []
            if transfer.totalBytes > 0 {
                parts.append("\(Fmt.bytesFixed(transfer.bytes)) of \(Fmt.bytesFixed(transfer.totalBytes))")
            } else {
                parts.append(transfer.kind == .move ? "Moving…" : "Preparing…")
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
        case .completed:
            let elapsed = (transfer.finished ?? Date()).timeIntervalSince(transfer.started)
            var s = transfer.kind == .move ? "Moved" : "Done"
            if transfer.totalBytes > 0 { s += " · \(Fmt.bytesFixed(transfer.totalBytes))" }
            if transfer.isFolder, transfer.filesTotal > 0 { s += " · \(transfer.filesTotal) files" }
            s += " in \(Fmt.durationFixed(elapsed))"
            if transfer.totalBytes > 0, elapsed > 0 {
                s += " · \(Fmt.speedFixed(Double(transfer.totalBytes) / elapsed)) average"
            }
            return s
        case .cancelled:
            return "Stopped" + (transfer.bytes > 0 ? " after \(Fmt.bytesFixed(transfer.bytes))" : "") + " · can be resumed"
        case .failed(let message):
            return "Failed: \(message)"
        }
    }
}

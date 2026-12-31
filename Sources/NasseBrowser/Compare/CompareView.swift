import AppKit
import SwiftUI

/// "Compare & Verify…" in the browser's context menu: a window of its own for each comparison.
@MainActor
enum CompareWindow {
    private static var windows: [NSWindow: NSObjectProtocol] = [:]

    @discardableResult
    static func open(_ item: RemoteItem) -> Comparison {
        let comparison = Comparison(path: item.path, name: item.name, isDir: item.isDir)
        let host = NSHostingController(rootView: CompareView(comparison: comparison))
        host.sizingOptions = [.minSize]
        let w = NSWindow(contentViewController: host)
        w.title = "Compare & Verify “\(item.name)”"
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        w.isReleasedWhenClosed = false
        w.setContentSize(NSSize(width: 580, height: 540))
        w.center()
        if let last = windows.keys.first(where: \.isVisible) {
            w.setFrameTopLeftPoint(NSPoint(x: last.frame.minX + 24, y: last.frame.maxY - 24))
        }
        comparison.close = { [weak w] in w?.close() }
        windows[w] = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak w] _ in
            MainActor.assumeIsolated {
                comparison.leave()
                if let w, let observer = windows.removeValue(forKey: w) { NotificationCenter.default.removeObserver(observer) }
            }
        }
        w.makeKeyAndOrderFront(nil)
        return comparison
    }
}

struct CompareView: View {
    @ObservedObject var comparison: Comparison
    @State private var isTargeted = false
    @State private var plan: UpdatePlan?
    @State private var showsDates = false
    @AppStorage(PrefKey.readOnly) private var readOnly = false

    private var what: String { comparison.isDir ? "folder" : "file" }

    var body: some View {
        VStack(spacing: 0) {
            if case .done = comparison.state, let local = comparison.local {
                bar(local)
            } else {
                HStack(spacing: 12) {
                    side("On the server", name: comparison.name, detail: RemotePath.display(comparison.path))
                    Image(systemName: "arrow.left.arrow.right").foregroundStyle(.secondary)
                    if let local = comparison.local {
                        side("On this Mac", name: local.lastPathComponent,
                             detail: (local.path as NSString).abbreviatingWithTildeInPath)
                            .overlay { if isTargeted { dropBorder } }
                    } else {
                        dropArea
                    }
                }
                .frame(height: 104)
                .padding(16)
            }
            if let problem = comparison.problem {
                Text(problem).font(.callout).foregroundStyle(.orange).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal).padding(.vertical, 8)
            }
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            if comparison.isRunning {
                Divider()
                Button("Stop") { comparison.stop() }.padding(12)
            } else if UpdatePlan.Direction.allCases.contains(where: canUpdate) {
                Divider()
                ZStack {
                    updateButton(.server, "arrow.left").frame(maxWidth: .infinity, alignment: .leading)
                    updateButton(.both, "arrow.left.arrow.right")
                    updateButton(.mac, "arrow.right").frame(maxWidth: .infinity, alignment: .trailing)
                }
                .padding(12)
                // (Hidden while single files are copied, but the list keeps its height.)
                .opacity(comparison.isFixing ? 0 : 1)
                .disabled(comparison.isFixing)
                .accessibilityHidden(comparison.isFixing)
            }
        }
        .frame(minWidth: 500, minHeight: 380)
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            if plan != nil { return false }         // the question is about what is compared now
            return comparison.use(urls)
        } isTargeted: { isTargeted = $0 }
        .alert(plan?.question ?? "", isPresented: Binding { plan != nil } set: { if !$0 { plan = nil } }, presenting: plan) { p in
            Button(p.item == nil ? UpdatePlan.title(p.direction) : "Replace") {
                if p.item == nil { comparison.update(p) } else { comparison.fix(p) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { p in
            Text(p.explanation(name: comparison.name))
        }
    }

    /// There's something to copy, and it's allowed.
    private func canUpdate(_ direction: UpdatePlan.Direction) -> Bool {
        guard case .done = comparison.state, let p = comparison.plans[direction] else { return false }
        return !p.isEmpty && !(readOnly && p.changesServer)
    }

    @ViewBuilder private func updateButton(_ direction: UpdatePlan.Direction, _ symbol: String) -> some View {
        if canUpdate(direction) {
            Button { plan = comparison.plans[direction] } label: { Label(UpdatePlan.title(direction), systemImage: symbol) }
                .help(help(direction))
        }
    }

    private func help(_ direction: UpdatePlan.Direction) -> String {
        switch direction {
        case .server: "Copies what is missing or different from this Mac to the server"
        case .both: "Copies what is missing in both directions; where files differ, the newer one replaces the older one"
        case .mac: "Copies what is missing or different from the server to this Mac"
        }
    }

    /// The two sides in one line, to leave room for the result.
    private func bar(_ local: URL) -> some View {
        HStack(spacing: 10) {
            Image(nsImage: FileTypeInfo.icon(name: comparison.name, isDir: comparison.isDir)).resizable().frame(width: 16, height: 16)
            barPath(RemotePath.display(comparison.path), "On the server").frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "arrow.left.arrow.right").foregroundStyle(.secondary)
            barPath((local.path as NSString).abbreviatingWithTildeInPath, "On this Mac").frame(maxWidth: .infinity, alignment: .trailing)
        }
        .font(.callout)
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(isTargeted ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.08))
    }

    private func barPath(_ path: String, _ side: String) -> some View {
        Text(path).lineLimit(1).truncationMode(.middle).help("\(side): \(path)").accessibilityLabel("\(side): \(path)")
    }

    private func side(_ title: String, name: String, detail: String) -> some View {
        VStack(spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Image(nsImage: FileTypeInfo.icon(name: name, isDir: comparison.isDir)).resizable().frame(width: 40, height: 40)
            Text(name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(detail)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var dropBorder: some View {
        RoundedRectangle(cornerRadius: 10)
            .strokeBorder(isTargeted ? Color.accentColor : Color.secondary.opacity(0.5), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
    }

    private var dropArea: some View {
        VStack(spacing: 8) {
            Text("Drag the \(what) on this Mac here").foregroundStyle(.secondary)
            Button("Choose…", action: choose)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(isTargeted ? Color.accentColor.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 10))
        .overlay { dropBorder }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !comparison.isDir
        panel.canChooseDirectories = comparison.isDir
        panel.prompt = "Compare"
        panel.message = "Choose the \(what) to compare with “\(comparison.name)” on the server."
        panel.resolvesAliases = LocalFiles.followsLinks
        if panel.runModal() == .OK { comparison.use(LocalFiles.chosen(panel)) }
    }

    // MARK: Result

    /// What it will compare, as chosen in the settings.
    private var methods: String {
        let m = Comparison.Methods.current(isDir: comparison.isDir)
        // (Files in folders are always matched by name.)
        let all = [(m.names || comparison.isDir, "names"), (m.sizes, "sizes"), (m.contents, "contents (MD5)"), (m.dates, "modified dates")]
            .filter(\.0).map(\.1)
        guard let last = all.last else { return "" }
        return "Compares " + (all.count > 1 ? all.dropLast().joined(separator: ", ") + " and " : "") + last + ".\n"
    }

    @ViewBuilder private var content: some View {
        switch comparison.state {
        case .waiting:
            if comparison.local == nil {
                Text("\(methods)Nothing is copied until you choose to.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary).padding()
            } else {
                VStack(spacing: 10) {
                    Text("Stopped").foregroundStyle(.secondary)
                    Button("Try Again") { comparison.start() }
                }
            }
        case .listing:
            ProgressView(comparison.isDir ? "Listing the files…" : "Comparing…").controlSize(.small)
        case .comparing:
            TimelineView(.periodic(from: .now, by: 0.5)) { time in
                progress(comparison.progress(at: time.date))
            }
            .frame(maxWidth: 380).padding()
        case .failed(let message):
            VStack(spacing: 14) {
                verdict("exclamationmark.triangle.fill", .orange, "That didn’t work", message)
                Button("Try Again") { comparison.start() }
            }
            .padding()
        case .done(let report):
            if hasList(report) {
                VStack(spacing: 8) {
                    summary(report).padding(.top, 12).padding(.horizontal)
                    folderDetails(report)
                }
            } else {
                // In the middle; scrolls if the window is too low.
                ViewThatFits(in: .vertical) {
                    result(report)
                    ScrollView { result(report) }
                }
            }
        }
    }

    private func result(_ r: Comparison.Report) -> some View {
        VStack(spacing: 18) {
            summary(r)
            if !comparison.isDir { fileDetails(r) }
            if comparison.isDir && !r.dates.isEmpty {
                Button("Show \(r.dates.count.formatted()) different modified date\(r.dates.count == 1 ? "" : "s")") { showsDates = true }
                    .buttonStyle(.link).font(.callout)
            }
            if comparison.isDir && !r.links.isEmpty { linkNote(r) }
        }
        .padding()
        .frame(maxWidth: .infinity)
    }

    private func progress(_ p: Comparison.Progress) -> some View {
        VStack(spacing: 8) {
            Text(p.file ?? " ")                 // (a space: nothing moves when there's none for a moment)
                .lineLimit(1).truncationMode(.middle).help(p.file ?? "")
            if let f = p.fraction {
                ProgressView(value: f)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            HStack {
                Text(p.fraction.map { "\(Int($0 * 100)) %" } ?? "\(Fmt.duration(Int(p.elapsed))) so far")
                Spacer()
                if let left = p.secondsLeft {
                    Text("About \(Fmt.duration(max(1, Int(left.rounded(.up))))) left")
                } else {
                    Text(p.fraction == nil ? "Estimating the time left…" : "Waiting for the server…").foregroundStyle(.secondary)
                }
            }
            .monospacedDigit()
            Text(comparison.filesTotal > 1
                 ? "Comparing contents: \(comparison.filesDone.formatted()) of \(files(comparison.filesTotal)) · \(Fmt.bytes(comparison.bytesTotal))"
                 : "Comparing contents · \(Fmt.bytes(comparison.bytesTotal))")
                .monospacedDigit().foregroundStyle(.secondary)
            if p.fraction == nil && comparison.filesTotal == 1 {
                Text("This Mac has read \(Int(p.mac * 100)) %. The server doesn’t tell how far it is; next time its speed is known.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func verdict(_ symbol: String, _ color: Color, _ title: String, _ detail: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 40)).foregroundStyle(color)
            Text(title).font(.title3.weight(.semibold))
            Text(detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func files(_ n: Int) -> String { "\(n.formatted()) file\(n == 1 ? "" : "s")" }

    private func hasList(_ r: Comparison.Report) -> Bool {
        comparison.isDir && (!r.differences.isEmpty || (showsDates && !r.dates.isEmpty))
    }

    /// The result in words, the numbers, and a button to close the window. Lower if a list follows.
    private func summary(_ r: Comparison.Report) -> some View {
        let small = hasList(r)
        let (symbol, color) = switch r.verdict {
        case .same: ("checkmark.circle.fill", Color.green)
        case .unsure: ("questionmark.circle.fill", Color.orange)
        case .different: ("notequal.circle.fill", r.differences.contains { $0.kind != .unknown } ? Color.red : .orange)
        }
        let icon = Image(systemName: symbol).font(.system(size: small ? 20 : 40)).foregroundStyle(color)
        let title = Text(title(r)).font(small ? .headline : .title3.weight(.semibold)).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        return VStack(spacing: small ? 4 : 8) {
            if small { HStack(spacing: 8) { icon; title } } else { icon; title }
            Text(numbers(r)).font(.callout).foregroundStyle(.secondary).monospacedDigit()
            Button("Close") { comparison.close() }.keyboardShortcut(.cancelAction).padding(.top, small ? 2 : 6)
        }
        .frame(maxWidth: .infinity)
    }

    /// "11 differences · 43 files, 43.6 MB compared"
    private func numbers(_ r: Comparison.Report) -> String {
        let real = r.differences.filter { $0.kind != .unknown }.count
        return (comparison.isDir && real > 0 ? "\(real.formatted()) difference\(real == 1 ? "" : "s") · " : "")
            + (comparison.isDir ? "\(files(r.files)), " : "") + Fmt.bytes(r.bytes)
            + (r.methods.contents && r.noChecksums == nil ? " compared" : "")
    }

    private func title(_ r: Comparison.Report) -> String {
        let both = comparison.isDir ? "folders" : "files"
        let unknown = r.differences.filter { $0.kind == .unknown }.count
        let unknownItems = "\(unknown.formatted()) item\(unknown == 1 ? "" : "s") couldn’t be compared"
        // Why the contents weren't compared, if so.
        let noContents = r.noChecksums.map { "the contents couldn’t be compared: \($0)" }
            ?? (r.methods.contents ? nil : "the contents weren’t compared (turned off in Settings)")
        switch r.verdict {
        case .same:
            if let noContents { return "The \(both) look the same, but \(noContents)" }
            return "The \(both) are the same" + (r.dates.isEmpty ? "" : ", only the modified date\(r.dates.count == 1 ? " differs" : "s differ")")
        case .unsure:
            if unknown > 0 { return "Everything else matches, but \(unknownItems)" }
            if r.noChecksums != nil, let noContents { return "The \(both) look the same, but \(noContents)" }
            return "Nothing was compared: everything is turned off in Settings → Compare & Verify"
        case .different where !r.differences.contains { $0.kind != .unknown }:
            let names = "The names are different"
            if let noContents { return "\(names), and \(noContents)" }
            return unknown > 0 ? "\(names), and \(unknownItems)" : "\(names), but the contents are the same"
        case .different:
            if comparison.isDir {
                return "The folders are different" + (r.nameDiffers ? ", and so are their names" : "") + (noContents.map { ". Also, \($0)" } ?? "")
            }
            return (r.nameDiffers ? "The names and " : "The ")
                + (r.server?.size == r.mac?.size ? "contents are different, but the sizes match" : "sizes are different")
        }
    }

    private func fileDetails(_ r: Comparison.Report) -> some View {
        let s = r.server, m = r.mac
        let sizesMatch = s?.size == m?.size
        let noMD5 = !r.methods.contents ? "not compared" : sizesMatch ? "not available" : "not needed"
        return VStack(spacing: 0) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 7) {
                GridRow {
                    Text("")
                    Text("")
                    Text("On the server")
                    Text("On this Mac")
                }
                .font(.caption).foregroundStyle(.secondary)
                row("Name", comparison.name, comparison.local?.lastPathComponent ?? "", same: r.methods.names ? !r.nameDiffers : nil)
                row("Size", s.map { "\($0.size.formatted()) bytes" }, m.map { "\($0.size.formatted()) bytes" }, same: r.methods.sizes || r.methods.contents ? sizesMatch : nil)
                row("MD5", r.serverMD5 ?? noMD5, r.macMD5 ?? noMD5,
                    same: r.serverMD5 == nil ? nil : r.serverMD5 == r.macMD5, mono: r.serverMD5 != nil)
                row("Modified", s?.modified.map(Fmt.date.string), m?.modified.map(Fmt.date.string), same: r.methods.dates ? r.dates.isEmpty : nil, counts: false)
            }
            .font(.callout)
            .padding(.horizontal, 20)
            if !r.dates.isEmpty { dateNote.padding(.horizontal, 20).padding(.top, 6) }
        }
    }

    private var dateNote: some View {
        Text("Modified dates don’t count as a difference: most servers set them when a file is uploaded.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    /// `same`: nil if not compared. `counts`: a difference matters.
    private func row(_ title: String, _ a: String?, _ b: String?, same: Bool?, counts: Bool = true, mono: Bool = false) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Image(systemName: same == nil ? "minus" : same! ? "checkmark" : "notequal")
                .foregroundStyle(same == nil ? Color.secondary : same! ? .green : counts ? .red : .secondary)
                .accessibilityLabel(same == nil ? "Not compared" : same! ? "The same" : "Different")
            ForEach([a, b].indices, id: \.self) { i in
                Text([a, b][i] ?? "—").font(mono ? .caption.monospaced() : .callout).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func folderDetails(_ r: Comparison.Report) -> some View {
        List {
            ForEach(Comparison.Difference.Kind.allCases, id: \.self) { kind in
                let items = r.differences.filter { $0.kind == kind }
                if !items.isEmpty {
                    Section("\(title(kind)) (\(items.count.formatted()))") {
                        ForEach(items) { d in line(d.path.isEmpty ? comparison.name : d.path, isDir: d.isDir, d.detail) { fixButtons(d, r) } }
                    }
                }
            }
            if !r.dates.isEmpty {
                DisclosureGroup(isExpanded: $showsDates) {
                    ForEach(r.dates) { d in
                        line(d.path, isDir: false, "\(Fmt.date.string(from: d.server)) on the server, \(Fmt.date.string(from: d.mac)) on this Mac")
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Different modified date (\(r.dates.count.formatted()))")
                        dateNote
                    }
                }
            }
            if !r.links.isEmpty {
                linkNote(r)
            }
        }
        .listStyle(.inset)
    }

    private func linkNote(_ r: Comparison.Report) -> some View {
        Text("\(r.links.count) symbolic link\(r.links.count == 1 ? " on this Mac wasn’t" : "s on this Mac weren’t") compared.")
            .font(.caption).foregroundStyle(.secondary)
    }

    private func title(_ kind: Comparison.Difference.Kind) -> String {
        switch kind {
        case .contents: "Different contents"
        case .size: "Different size"
        case .kind: "File on one side, folder on the other"
        case .onlyServer: "Only on the server"
        case .onlyMac: "Only on this Mac"
        case .unknown: "Couldn’t be compared"
        }
    }

    /// Resolve one difference: to the server on the left, to this Mac on the right.
    @ViewBuilder private func fixButtons(_ d: Comparison.Difference, _ r: Comparison.Report) -> some View {
        switch comparison.fixes[d.path] {
        case .copying: ProgressView().controlSize(.small).help("Copying. The Transfers window shows how far it is.")
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).help("Copied")
        case .failed(let message):
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).help(message).accessibilityLabel(message)
            fixButton(d, r, .server)
            fixButton(d, r, .mac)
        case nil:
            fixButton(d, r, .server)
            fixButton(d, r, .mac)
        }
    }

    @ViewBuilder private func fixButton(_ d: Comparison.Difference, _ r: Comparison.Report, _ direction: UpdatePlan.Direction) -> some View {
        if let all = comparison.plans[direction], all.includes(d.path), !(direction == .server && readOnly) {
            let toServer = direction == .server
            let replaces = d.kind == .contents || d.kind == .size
            Button {
                let p = all.only(d.path, r)
                if p.replacedOnServer.isEmpty && p.replacedOnMac.isEmpty { comparison.fix(p) } else { plan = p }
            } label: {
                Label(toServer ? "Put to server" : "Put to local", systemImage: toServer ? "arrow.left" : "arrow.right")
            }
            .controlSize(.small)
            .help(replaces ? (toServer ? "Replace the one on the server with the one from this Mac" : "Replace the one on this Mac with the one from the server")
                  : (toServer ? "Copy it to the server" : "Copy it to this Mac"))
        }
    }

    private func line(_ path: String, isDir: Bool, _ detail: String, @ViewBuilder buttons: () -> some View = { EmptyView() }) -> some View {
        HStack(spacing: 8) {
            Image(nsImage: FileTypeInfo.icon(name: RemotePath.name(path), isDir: isDir)).resizable().frame(width: 16, height: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(path).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(path)
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            buttons()
        }
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
    }
}

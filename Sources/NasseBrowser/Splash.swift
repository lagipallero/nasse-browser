import AppKit
import Combine
import SwiftUI

/// The splash window. While connecting it shows progress; if connecting fails it shows the
/// "Can't connect" screen (Try Again / Settings / Show Browser) and stays up while the app keeps
/// retrying, fading into the browser once connected. At launch the browser window stays
/// invisible behind it; later reconnects show it over the browser.
@MainActor
final class SplashController {
    static let shared = SplashController()

    private var window: NSWindow?
    private weak var browserWindow: NSWindow?
    private var hidingBrowser = false
    private var shownAt = Date()
    private var subscription: AnyCancellable?
    private var dismissing = false

    /// Called by the browser view as soon as it has a window.
    func registerBrowserWindow(_ w: NSWindow) {
        browserWindow = w
        if window != nil && hidingBrowser { w.alphaValue = 0 }
    }

    /// Shows the splash until `AppModel.connection` is no longer `.connecting`.
    func show(hideBrowser: Bool) {
        guard window == nil else { return }
        hidingBrowser = hideBrowser
        dismissing = false
        if hideBrowser { browserWindow?.alphaValue = 0 }

        let size = NSSize(width: 420, height: 330)
        let w = KeyableWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = true
        w.isReleasedWhenClosed = false
        w.isMovableByWindowBackground = true
        w.collectionBehavior = [.moveToActiveSpace, .transient]

        let blur = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 18
        blur.layer?.masksToBounds = true
        let host = NSHostingView(rootView: SplashView())
        host.frame = blur.bounds
        host.autoresizingMask = [.width, .height]
        blur.addSubview(host)
        w.contentView = blur

        if let parent = browserWindow, !hideBrowser, parent.isVisible {
            // Centre over the browser when reconnecting.
            let f = parent.frame
            w.setFrameOrigin(NSPoint(x: f.midX - size.width / 2, y: f.midY - size.height / 2))
        } else {
            w.center()
        }
        w.alphaValue = 1
        w.orderFrontRegardless()
        w.invalidateShadow()
        window = w
        shownAt = Date()

        subscription = AppModel.shared.$connection.sink { [weak self] state in
            switch state {
            case .connected, .notConfigured, .disconnected:
                self?.dismiss()
            case .failed:
                // Show the error and its buttons; take keyboard focus so Return = Try Again.
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        NSApp.activate()
                        self?.window?.makeKeyAndOrderFront(nil)
                    }
                }
            case .connecting:
                break
            }
        }
    }

    /// "Show Browser": close the splash right away and show the browser (with its own error screen).
    func closeNow() {
        shownAt = .distantPast
        dismiss()
    }

    private func dismiss() {
        guard let w = window, !dismissing else { return }
        dismissing = true
        subscription = nil
        // Stay up for at least a moment so a fast connection doesn't just flicker.
        let wait = max(0, 0.7 - Date().timeIntervalSince(shownAt))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let browser = self.browserWindow
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.25
                    w.animator().alphaValue = 0
                    if self.hidingBrowser { browser?.animator().alphaValue = 1 }
                }, completionHandler: {
                    MainActor.assumeIsolated {
                        w.orderOut(nil)
                        browser?.alphaValue = 1
                        browser?.makeKeyAndOrderFront(nil)
                        self.window = nil
                        self.hidingBrowser = false
                        self.dismissing = false
                    }
                })
            }
        }
    }
}

/// Borderless windows normally can't become key; the splash must, for its buttons and Return.
private final class KeyableWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

struct SplashView: View {
    @ObservedObject private var app = AppModel.shared

    var body: some View {
        if case .failed(let message) = app.connection {
            failure(message)
        } else {
            connecting
        }
    }

    private func failure(_ message: String) -> some View {
        let lines = message.components(separatedBy: "\n")
        let retrying = lines.last?.hasPrefix("Trying again automatically") == true
        let detail = (retrying ? lines.dropLast() : lines[...]).joined(separator: "\n")
        return VStack(spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 64, height: 64)
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 22))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .orange)
                    .offset(x: 4, y: 4)
            }
            Text("Can’t Connect to \(app.settings.displayName)")
                .font(.title3.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(5)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if retrying {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Trying again automatically…")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                Button("Settings…") {
                    NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
                }
                Button("Show Browser") { SplashController.shared.closeNow() }
                Button("Try Again") { Task { await AppModel.shared.connect() } }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var connecting: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
            Text("nasse-browser")
                .font(.title2.weight(.semibold))
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(app.connectStep.isEmpty ? "Connecting to \(app.settings.displayName)…" : app.connectStep)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Hands the hosting NSWindow of a SwiftUI view to a closure.
struct WindowAccessor: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let v = Reader()
        v.onWindow = onWindow
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    final class Reader: NSView {
        var onWindow: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindow?(window) }
        }
    }
}

import AppKit
import FoldedCore
import SwiftUI
@preconcurrency import UserNotifications

@MainActor
final class AppLifecycleDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var model: AppModel?
    private var closeObserver: NSObjectProtocol?
    private var keyObserver: NSObjectProtocol?
    private var isTerminating = false
    private var didReplyToTerminate = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Single-instance guard: prevent duplicate Menu Bar icons & TDLib database lock contention
        if let bundleID = Bundle.main.bundleIdentifier, bundleID == AppPaths.defaultBundleID {
            let myPID = ProcessInfo.processInfo.processIdentifier
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != myPID && !$0.isTerminated }
            if let existing = others.first {
                existing.activate(options: [.activateAllWindows])
                Darwin.exit(0)
            }
        }

        UNUserNotificationCenter.current().delegate = self

        // Dynamically show Dock icon ONLY while the Setup/Preferences window is open;
        // tuck away into Menu Bar (.accessory) as soon as the user closes it.
        keyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] notif in
            guard let win = notif.object as? NSWindow else { return }
            let isMain = MainActor.assumeIsolated { Self.isMainAppWindow(win) }
            guard isMain else { return }
            Task { @MainActor [weak self] in
                self?.syncDockPolicy()
            }
        }

        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] notif in
            guard let win = notif.object as? NSWindow else { return }
            let isMain = MainActor.assumeIsolated { Self.isMainAppWindow(win) }
            guard isMain else { return }
            // Do NOT retain the closing NSWindow across async sleep!
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(80))
                self?.syncDockPolicy()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag, let model else { return true }
        Task { @MainActor in
            if model.isAuthenticated {
                await model.revealInFinder()
            } else {
                NSApp.setActivationPolicy(.regular)
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        return !model.isAuthenticated
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateNow }
        isTerminating = true

        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
            self.closeObserver = nil
        }
        if let keyObserver {
            NotificationCenter.default.removeObserver(keyObserver)
            self.keyObserver = nil
        }

        // Dismiss any modal sheets & hide app windows immediately so UI disappears cleanly on Quit
        for win in NSApp.windows {
            for sheet in win.sheets {
                win.endSheet(sheet)
            }
            win.orderOut(nil)
        }

        guard let model else { return .terminateNow }

        // Cleanly stop FSEvents, IPC, and TDLib BEFORE macOS exits, with a hard 1.5s cap
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            self?.finishTermination()
        }

        Task { @MainActor [weak self] in
            await model.shutdownAsync()
            self?.finishTermination()
        }
        return .terminateLater
    }

    private func finishTermination() {
        guard !didReplyToTerminate else { return }
        didReplyToTerminate = true
        NSApp.reply(toApplicationShouldTerminate: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            Darwin.exit(0)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Stay alive quietly in the Menu Bar so Finder File Provider & FSEvents Mirrors keep running
        false
    }

    private func syncDockPolicy() {
        guard !isTerminating else { return }
        let hasVisibleMainWindow = NSApp.windows.contains { win in
            Self.isMainAppWindow(win) && win.isVisible && !win.isMiniaturized
        }
        let target: NSApplication.ActivationPolicy = hasVisibleMainWindow ? .regular : .accessory
        if NSApp.activationPolicy() != target {
            NSApp.setActivationPolicy(target)
        }
    }

    private static func isMainAppWindow(_ window: NSWindow) -> Bool {
        // Ignore MenuBarExtra popovers, status bar windows, and panels
        guard !(window is NSPanel) else { return false }
        let cls = NSStringFromClass(type(of: window))
        if cls.contains("StatusBar") || cls.contains("MenuBar") || cls.contains("Popover") {
            return false
        }
        return window.styleMask.contains(.titled)
    }

    // MARK: - UNUserNotificationCenterDelegate (Click on Update Notification)

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let action = response.notification.request.content.userInfo["action"] as? String
        if action == "show_update" {
            await MainActor.run {
                self.model?.openUpdateFromNotification()
            }
        } else if action == "open_encryption" {
            await MainActor.run {
                self.model?.openEncryptionSettingsFromNotification()
            }
        }
    }
}

@main
struct FoldedCloudApp: App {
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        // Single-instance compact window for Telegram Sign-In, Onboarding, and Preferences
        Window("Folded Cloud", id: "main") {
            RootRouterView()
                .environment(model)
                .task {
                    delegate.model = model
                    await model.bootstrap()
                }
        }
        .defaultSize(width: 460, height: 590)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(L10n.tr("menu.openDrive")) {
                    Task { await model.revealInFinder() }
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])

                Button(L10n.tr("menu.syncTelegram")) {
                    Task { await model.syncNow() }
                }
                .keyboardShortcut("r", modifiers: .command)

                Divider()

                Button(L10n.tr("menu.checkUpdates")) {
                    Task { await model.checkForUpdates(manual: true) }
                }
            }
        }

        // Always-available native Menu Bar Agent (iCloud / Google Drive style)
        MenuBarExtra {
            MenuBarContentView()
                .environment(model)
        } label: {
            Image("MenuBarIcon")
                .renderingMode(.template)
                .accessibilityLabel("Folded Cloud")
        }
        .menuBarExtraStyle(.window)
    }
}

struct RootRouterView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var didAutoHideForBackgroundLaunch = false

    private var launchedInBackground: Bool {
        CommandLine.arguments.contains("--background")
    }

    private var fixedWindowSize: CGSize? {
        switch model.authState {
        case .ready:
            if model.isPreparingWorkspace {
                return CGSize(width: 460, height: 590)
            } else if model.needsOnboarding {
                return CGSize(width: 560, height: 560)
            } else {
                return nil
            }
        default:
            return CGSize(width: 460, height: 590)
        }
    }

    var body: some View {
        Group {
            switch model.authState {
            case .ready:
                if model.isPreparingWorkspace {
                    AuthFlowView()
                        .frame(width: 460, height: 590)
                } else if model.needsOnboarding {
                    OnboardingStorageView()
                        .frame(width: 560, height: 560)
                } else {
                    SettingsView()
                }
            default:
                AuthFlowView()
                    .frame(width: 460, height: 590)
            }
        }
        .background(WindowFrameEnforcer(fixedSize: fixedWindowSize))
        .onAppear {
            model.registerMainWindowOpener {
                openWindow(id: "main")
            }
            if launchedInBackground && model.isAuthenticated && !didAutoHideForBackgroundLaunch {
                didAutoHideForBackgroundLaunch = true
                dismissWindow(id: "main")
            }
        }
        .onChange(of: model.isAuthenticated) { _, authed in
            if launchedInBackground && authed && !didAutoHideForBackgroundLaunch {
                didAutoHideForBackgroundLaunch = true
                dismissWindow(id: "main")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AppModel.openMainWindowNotification)) { _ in
            openWindow(id: "main")
        }
        .overlay(alignment: .bottom) {
            if let message = model.bannerMessage {
                HStack(spacing: 10) {
                    Image(systemName: model.bannerIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(model.bannerIsError ? .red : .green)
                    Text(message)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button {
                        model.bannerMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(model.bannerIsError ? Color.red.opacity(0.35) : Color.primary.opacity(0.1), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.12), radius: 14, y: 6)
                .padding(.bottom, 18)
                .padding(.horizontal, 20)
                .frame(maxWidth: 420)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .clipped()
        .animation(.spring(duration: 0.25), value: model.bannerMessage)
    }
}

private struct WindowFrameEnforcer: NSViewRepresentable {
    let fixedSize: CGSize?

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            apply(to: view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            apply(to: nsView.window)
        }
    }

    @MainActor
    private func apply(to window: NSWindow?) {
        guard let window, let size = fixedSize else { return }
        let current = window.contentRect(forFrameRect: window.frame).size
        if abs(current.width - size.width) > 2 || abs(current.height - size.height) > 2 {
            window.setContentSize(size)
            window.center()
        }
    }
}

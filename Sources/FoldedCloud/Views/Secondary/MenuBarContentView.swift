import AppKit
import FoldedCore
import SwiftUI

/// Primary daily UI for Folded Cloud — native macOS Menu Bar agent popover (iCloud / Google Drive style).
struct MenuBarContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header
            HStack(spacing: 10) {
                Image("BrandLogo")
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 30, height: 30)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    )

                VStack(alignment: .leading, spacing: 1) {
                    Text("Folded Cloud")
                        .font(.system(size: 13.5, weight: .semibold))
                    if let profile = model.userProfile {
                        Text(profile.displayName)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    } else {
                        Text(L10n.tr("menubar.signInRequired"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                statusDot
            }
            .padding(.horizontal, 6)

            Divider()

            // Live status / Active transfers in a stable fixed-height slot so macOS MenuBarExtra
            // never oscillates or gets stuck oversized with white top/bottom dead zones during fast mirror syncs.
            statusSection
                .frame(maxWidth: .infinity)
                .frame(height: statusSectionHeight, alignment: .center)
                .clipped()

            // Update banner in Menu Bar whenever a new GitHub Release is available
            if let update = model.updateState.availableUpdate {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(L10n.tr("menubar.updateAvailable", update.version.description))
                            .font(.system(size: 12, weight: .semibold))
                        Text(L10n.tr("menubar.clickToUpdate"))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(L10n.tr("common.update")) {
                        model.selectedSettingsTab = .general
                        model.showUpdateSheet = true
                        openMainWindow()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            Divider()

            // Actions
            VStack(spacing: 2) {
                if model.isAuthenticated {
                    MenuBarActionRow(
                        icon: "folder.fill",
                        title: model.fileProviderStatus == .needsUserApproval
                            ? L10n.tr("menubar.enableInFinder")
                            : L10n.tr("menubar.openInFinder")
                    ) {
                        dismiss()
                        Task {
                            if model.fileProviderStatus == .needsUserApproval {
                                await model.openFileProviderSettings()
                            } else {
                                await model.revealInFinder()
                            }
                        }
                    }

                    MenuBarActionRow(icon: "arrow.triangle.2.circlepath", title: L10n.tr("menubar.syncNow")) {
                        Task { await model.syncNow() }
                    }

                    MenuBarActionRow(icon: "folder.badge.gearshape", title: L10n.tr("menubar.mirrors")) {
                        model.selectedSettingsTab = .mirrors
                        openMainWindow()
                    }

                    MenuBarActionRow(icon: "gearshape", title: L10n.tr("menubar.settings")) {
                        model.selectedSettingsTab = .general
                        openMainWindow()
                    }

                    MenuBarActionRow(icon: "questionmark.circle", title: L10n.tr("menubar.help")) {
                        model.showHelpSheet = true
                        openMainWindow()
                    }
                } else {
                    MenuBarActionRow(icon: "person.badge.key", title: L10n.tr("menubar.signIn")) {
                        openMainWindow()
                    }
                }

                Divider()
                    .padding(.vertical, 4)

                MenuBarActionRow(icon: "power", title: L10n.tr("menubar.quit"), isDestructive: true) {
                    dismiss()
                    NSApp.terminate(nil)
                }
            }
        }
        .padding(12)
        .frame(width: 300)
        .fixedSize(horizontal: false, vertical: true)
        .transaction { txn in
            // Disable implicit vertical frame animations inside MenuBarExtra(.window) to prevent
            // NSPopover / NSGlassEffectWindow height desync on rapid transfer state transitions.
            txn.animation = nil
        }
        .onAppear {
            model.registerMainWindowOpener {
                openWindow(id: "main")
            }
        }
    }

    private var statusSectionHeight: CGFloat {
        if !model.isAuthenticated {
            return 42
        }
        if model.storageHubHealth.hasSecurityWarning || model.storageHubHealth.isInaccessible {
            return 104
        }
        if model.fileProviderStatus != .enabled {
            return 104
        }
        // Strictly constant height whether 0, 1, or 10 transfers are active -> zero popover jumping!
        return 72
    }

    @ViewBuilder
    private var statusSection: some View {
        if !model.isAuthenticated {
            Text(L10n.tr("menubar.signInPrompt"))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .padding(.horizontal, 6)
        } else if model.storageHubHealth.hasSecurityWarning || model.storageHubHealth.isInaccessible {
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    model.storageHubHealth.isInaccessible
                        ? L10n.tr("menubar.channelDeleted")
                        : L10n.tr("menubar.channelLeakRisk"),
                    systemImage: "exclamationmark.shield.fill"
                )
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.red)
                .lineLimit(1)

                Text(
                    model.storageHubHealth.isInaccessible
                        ? L10n.tr("menubar.channelDeletedDesc")
                        : L10n.tr("menubar.channelLeakDesc")
                )
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(2)

                Button(L10n.tr("menubar.openSettings")) {
                    model.selectedSettingsTab = .general
                    openMainWindow()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
        } else if model.fileProviderStatus != .enabled {
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    model.fileProviderStatus == .needsUserApproval
                        ? L10n.tr("menubar.driveNotEnabled")
                        : L10n.tr("menubar.driveDisconnected"),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.orange)
                .lineLimit(1)

                Text(
                    model.fileProviderStatus == .needsUserApproval
                        ? L10n.tr("menubar.driveApproveDesc")
                        : L10n.tr("menubar.driveReconnectDesc")
                )
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(2)

                Button(model.fileProviderStatus == .needsUserApproval ? L10n.tr("onboarding.openSystemSettings") : L10n.tr("menubar.connectDrive")) {
                    dismiss()
                    Task {
                        if model.fileProviderStatus == .needsUserApproval {
                            await model.openFileProviderSettings()
                        } else {
                            await model.reregisterFileProvider()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
        } else if !model.activeTransfers.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(L10n.tr("menubar.activeTransfers", Int64(model.activeTransfers.count)))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(L10n.tr("menubar.cancelAll")) {
                        Task { await model.transferEngine.cancelAllActive() }
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11))
                }

                ScrollView(.vertical, showsIndicators: model.activeTransfers.count > 1) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(model.activeTransfers.prefix(6)) { item in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Image(systemName: item.direction == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                                        .font(.system(size: 11))
                                        .foregroundStyle(Color.accentColor)
                                    Text(item.fileName)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 4)
                                    Text("\(Int(item.fractionCompleted * 100))%")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                    Button {
                                        Task { await model.transferEngine.cancelTransfer(id: item.id) }
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                                ProgressView(value: item.fractionCompleted)
                                    .progressViewStyle(.linear)
                            }
                        }
                    }
                }
                .frame(maxHeight: 50)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, 6)
        } else if let maint = model.maintenanceSnapshot {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: maint.job.status == .waitingNetwork ? "wifi.slash" : (maint.job.status == .paused ? "pause.circle.fill" : "gearshape.2.fill"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(maint.job.status == .waitingNetwork ? .orange : Color.accentColor)
                    Text(
                        maint.job.status == .waitingNetwork
                            ? L10n.tr("maint.menubar.waitingNet")
                            : (maint.job.status == .paused
                                ? L10n.tr("maint.menubar.paused", Int64(maint.job.processedFiles), Int64(maint.job.totalFiles))
                                : L10n.tr("maint.menubar.running", Int64(maint.job.processedFiles), Int64(maint.job.totalFiles)))
                    )
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    Spacer(minLength: 4)
                    Button(L10n.tr("common.open")) {
                        model.selectedSettingsTab = maint.job.operation == .reformatStorage ? .storage : .security
                        openMainWindow()
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11))
                }

                ProgressView(value: maint.job.fractionCompleted)
                    .progressViewStyle(.linear)

                Text(maint.statusDetail ?? maint.currentFileName ?? SettingsView.operationTitle(maint.job.operation))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .padding(.horizontal, 6)
        } else {
            VStack(spacing: 5) {
                HStack(spacing: 6) {
                    if model.isSyncingManifest {
                        ProgressView()
                            .controlSize(.mini)
                        Text(L10n.tr("menubar.syncing"))
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    } else {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.system(size: 13))
                        Text(L10n.tr("menubar.allSynced"))
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.primary)
                    }
                }

                let cloudSize = ByteCountFormatter.string(fromByteCount: model.storageStats.totalCloudBytes, countStyle: .file)
                let cacheSize = ByteCountFormatter.string(fromByteCount: model.storageStats.cachedBytes, countStyle: .file)
                Text(L10n.tr("menubar.statsLine", L10n.filesCount(model.storageStats.totalFiles), cloudSize, cacheSize))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .padding(.horizontal, 8)
        }
    }

    @ViewBuilder
    private var statusDot: some View {
        let color: Color = {
            if !model.isAuthenticated { return .secondary }
            if model.storageHubHealth.hasSecurityWarning || model.storageHubHealth.isInaccessible { return .red }
            if model.fileProviderStatus == .needsUserApproval { return .orange }
            if model.activeTransferCount > 0 || model.isSyncingManifest { return .accentColor }
            return .green
        }()

        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
    }

    private func openMainWindow() {
        dismiss()
        NSApp.setActivationPolicy(.regular)
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}

private struct MenuBarActionRow: View {
    let icon: String
    let title: String
    var isDestructive: Bool = false
    let action: () -> Void

    @State private var isHovered = false
    @State private var isPressed = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 18)
                    .foregroundStyle(isHovered ? .white : (isDestructive ? .red : .secondary))
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(isHovered ? .white : (isDestructive ? .red : .primary))
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        isHovered
                            ? (isDestructive ? Color.red.opacity(0.88) : Color.accentColor)
                            : Color.clear
                    )
            )
            .scaleEffect(isPressed ? 0.985 : 1.0)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    withAnimation(.easeOut(duration: 0.08)) { isPressed = true }
                }
                .onEnded { _ in
                    withAnimation(.spring(duration: 0.18)) { isPressed = false }
                }
        )
    }
}

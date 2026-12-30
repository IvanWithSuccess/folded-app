import AppKit
import FoldedCore
import SwiftUI

/// Compact, native Apple macOS Preferences window (iCloud Drive / Google Drive style).
/// Uses standard native `.regular` macOS control sizes throughout so every button, segmented tab,
/// toggle, and stepper aligns cleanly with the rest of macOS.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme

    @State private var revealedKey: String? = nil
    @State private var showImportKeySheet: Bool = false
    @State private var importKeyText: String = ""
    @State private var confirmLogout: Bool = false
    @State private var confirmResetSettings: Bool = false
    @State private var isLoggingOut: Bool = false

    private var chunkPresets: [(label: String, gb: Double)] {
        let maxGB = (model.userProfile?.isPremium == true) ? 3.9 : 1.9
        var list: [(String, Double)] = [
            (L10n.tr("settings.chunk.500mb"), 0.5),
            (L10n.tr("settings.chunk.1gb"), 1.0),
            (L10n.tr("settings.chunk.19gb"), 1.9)
        ]
        if maxGB > 1.9 {
            list.append((L10n.tr("settings.chunk.39gb"), 3.9))
        }
        return list
    }

    var body: some View {
        @Bindable var bindable = model

        VStack(spacing: 0) {
            // Unified Native Header — all controls at identical `.regular` macOS height
            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    Image("BrandLogo")
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 24, height: 24)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    Text("Folded Cloud")
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize()
                }

                Spacer(minLength: 12)

                Picker("", selection: $bindable.selectedSettingsTab) {
                    ForEach(SettingsTab.allCases) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(minWidth: 428, idealWidth: 448, maxWidth: 480)

                Spacer(minLength: 12)

                HStack(spacing: 8) {
                    Button {
                        Task {
                            if model.fileProviderStatus == .needsUserApproval {
                                await model.openFileProviderSettings()
                            } else if model.fileProviderStatus == .notRegistered {
                                await model.reregisterFileProvider()
                            } else {
                                await model.revealInFinder()
                            }
                        }
                    } label: {
                        Label("Finder", systemImage: "folder")
                    }
                    .buttonStyle(.borderedProminent)
                    .help(L10n.tr("settings.helpFinderToolbar"))

                    Button {
                        model.showHelpSheet = true
                    } label: {
                        Image(systemName: "questionmark.circle")
                    }
                    .buttonStyle(.bordered)
                    .help(L10n.tr("help.title"))
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            // Proactive Finder Setup Banner whenever virtual disk isn't active in Finder
            if model.fileProviderStatus != .enabled {
                finderDisconnectedBanner
                    .transition(.move(edge: .top).combined(with: .opacity))
                Divider()
            }

            // Proactive Storage Channel Security / Deletion Alert Banner
            if model.storageHubHealth.hasSecurityWarning || model.storageHubHealth.isInaccessible {
                storageHubAlertBanner
                    .transition(.move(edge: .top).combined(with: .opacity))
                Divider()
            }

            // Proactive New GitHub Release Update Banner
            if let availableUpdate = model.updateState.availableUpdate {
                updateAvailableBanner(availableUpdate)
                    .transition(.move(edge: .top).combined(with: .opacity))
                Divider()
            }

            // Active Tab Content (Smooth Apple Crossfade + Subtle Depth)
            ZStack {
                switch model.selectedSettingsTab {
                case .general:
                    scrollableTab {
                        profileCard
                        finderSection
                        updatesSection
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.99)))
                case .storage:
                    scrollableTab {
                        storageSection
                        resetDefaultsRow
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.99)))
                case .mirrors:
                    MirrorsView()
                        .transition(.opacity.combined(with: .scale(scale: 0.99)))
                case .security:
                    scrollableTab {
                        encryptionSection
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.99)))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.spring(response: 0.28, dampingFraction: 0.88), value: model.selectedSettingsTab)
            .animation(.spring(response: 0.3, dampingFraction: 0.86), value: model.fileProviderStatus)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: 760, idealWidth: 790, minHeight: 510, idealHeight: 550)
        .onAppear {
            model.refreshAutostartState()
            Task { await model.refreshFileProviderStatus() }
        }
        .onChange(of: model.selectedSettingsTab) { _, tab in
            if tab == .general {
                model.refreshAutostartState()
                Task { await model.refreshFileProviderStatus() }
            }
        }
        .alert(L10n.tr("settings.logoutAlertTitle"), isPresented: $confirmLogout) {
            Button(L10n.tr("common.cancel"), role: .cancel) {}
            Button(L10n.tr("common.signOut"), role: .destructive) {
                isLoggingOut = true
                Task {
                    await model.logout()
                    isLoggingOut = false
                }
            }
        } message: {
            Text(L10n.tr("settings.logoutAlertDesc"))
        }
        .alert(L10n.tr("settings.resetAlertTitle"), isPresented: $confirmResetSettings) {
            Button(L10n.tr("common.cancel"), role: .cancel) {}
            Button(L10n.tr("common.reset"), role: .destructive) {
                Task { await model.resetSettingsToDefaults() }
            }
        } message: {
            Text(L10n.tr("settings.resetAlertDesc"))
        }
        .sheet(isPresented: $bindable.showHelpSheet) {
            HelpGuideView {
                model.showHelpSheet = false
            }
        }
        .sheet(isPresented: $bindable.showUpdateSheet) {
            if let update = model.updateState.availableUpdate {
                UpdateDetailsSheet(update: update)
                    .environment(model)
            }
        }
        .sheet(isPresented: $showImportKeySheet) {
            VStack(alignment: .leading, spacing: 16) {
                Text(L10n.tr("settings.importKeyTitle"))
                    .font(.headline)
                Text(L10n.tr("settings.importKeyDesc"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                TextField("XXXX-XXXX-XXXX-…", text: $importKeyText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.caption, design: .monospaced))
                HStack {
                    Button(L10n.tr("common.cancel")) {
                        importKeyText = ""
                        showImportKeySheet = false
                    }
                    Spacer()
                    Button(L10n.tr("settings.importBtn")) {
                        do {
                            try model.importRecoveryKey(importKeyText)
                            importKeyText = ""
                            showImportKeySheet = false
                        } catch {
                            model.showBanner(error.localizedDescription, isError: true)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(importKeyText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(24)
            .frame(width: 440)
        }
        .sheet(isPresented: Binding(
            get: { model.lastGeneratedRecoveryKey != nil },
            set: { if !$0 { model.lastGeneratedRecoveryKey = nil } }
        )) {
            if let key = model.lastGeneratedRecoveryKey {
                RecoveryKeySheet(recoveryKey: key) {
                    model.lastGeneratedRecoveryKey = nil
                }
            }
        }
    }

    // MARK: - Proactive Finder Banner

    private var finderDisconnectedBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 16))
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 2) {
                Text(model.fileProviderStatus == .needsUserApproval
                    ? L10n.tr("settings.fpDisabledBannerTitle")
                    : L10n.tr("settings.fpNotConnectedBannerTitle"))
                    .font(.system(size: 13, weight: .semibold))
                Text(model.fileProviderStatus == .needsUserApproval
                    ? L10n.tr("settings.fpDisabledBannerDesc")
                    : L10n.tr("settings.fpNotConnectedBannerDesc"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            if model.fileProviderStatus == .needsUserApproval {
                Button(L10n.tr("settings.enableEllipsis")) {
                    Task { await model.openFileProviderSettings() }
                }
                .buttonStyle(.borderedProminent)

                Button(L10n.tr("common.check")) {
                    Task { await model.refreshFileProviderStatus() }
                }
                .buttonStyle(.bordered)
            } else {
                Button(L10n.tr("settings.connectDrive")) {
                    Task { await model.reregisterFileProvider() }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(Color.orange.opacity(colorScheme == .dark ? 0.14 : 0.08))
    }

    private func scrollableTab<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ScrollView {
            VStack(spacing: 18) {
                content()
            }
            .frame(maxWidth: 660)
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
    }

    private var resetDefaultsRow: some View {
        HStack {
            Spacer()
            Button(L10n.tr("settings.resetDefaultsBtn")) {
                confirmResetSettings = true
            }
            .buttonStyle(.bordered)
            Spacer()
        }
        .padding(.top, 4)
    }

    // MARK: - Profile Card

    private var profileCard: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.16))
                    .frame(width: 46, height: 46)
                Text(avatarInitial)
                    .font(.system(size: 19, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.accentColor)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(model.userProfile?.displayName ?? L10n.tr("settings.notSignedIn"))
                        .font(.system(size: 14.5, weight: .semibold))
                    if let profile = model.userProfile {
                        let occupiedDiskSize = ByteCountFormatter.string(
                            fromByteCount: model.storageStats.totalCloudBytes,
                            countStyle: .file
                        )
                        Text(
                            profile.isPremium
                                ? L10n.tr("settings.profileBadgePremium", occupiedDiskSize)
                                : L10n.tr("settings.profileBadgeStandard", occupiedDiskSize)
                        )
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(profile.isPremium ? .purple : .secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(
                                (profile.isPremium ? Color.purple : Color.primary).opacity(0.08),
                                in: Capsule()
                            )
                    }
                }

                if let profile = model.userProfile {
                    let details = [
                        profile.username.flatMap { $0.isEmpty ? nil : "@\($0)" },
                        profile.phoneNumber.isEmpty ? nil : "+\(profile.phoneNumber)"
                    ].compactMap { $0 }.joined(separator: " · ")
                    if !details.isEmpty {
                        Text(details)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer()

            if model.userProfile != nil {
                Button(role: .destructive) {
                    confirmLogout = true
                } label: {
                    if isLoggingOut {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(L10n.tr("common.signOut"))
                    }
                }
                .buttonStyle(.bordered)
                .disabled(isLoggingOut)
            }
        }
        .padding(16)
        .background(cardBackground)
    }

    private var avatarInitial: String {
        let name = model.userProfile?.displayName.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.first.map { String($0).uppercased() } ?? "T"
    }

    // MARK: - Finder & System

    private var finderSection: some View {
        SettingsGroup(
            title: L10n.tr("settings.virtualDriveSection"),
            footer: L10n.tr("settings.virtualDriveFooter")
        ) {
            SettingsRow(
                icon: "folder.fill",
                iconColor: .blue,
                title: L10n.tr("settings.driveRowTitle"),
                subtitle: finderStatusSubtitle
            ) {
                HStack(spacing: 8) {
                    if model.fileProviderStatus == .needsUserApproval {
                        Button(L10n.tr("settings.enableEllipsis")) {
                            Task { await model.openFileProviderSettings() }
                        }
                        .buttonStyle(.borderedProminent)
                    } else if model.fileProviderStatus == .enabled {
                        Button(L10n.tr("settings.reconnect")) {
                            Task { await model.reregisterFileProvider() }
                        }
                        .buttonStyle(.bordered)
                        .help(L10n.tr("settings.reconnectHelp"))

                        Button(L10n.tr("common.open")) {
                            Task { await model.revealInFinder() }
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button(L10n.tr("settings.connectShort")) {
                            Task { await model.reregisterFileProvider() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }

            Divider().padding(.leading, 48)

            SettingsRow(
                icon: "tray.full.fill",
                iconColor: model.storageHubHealth.isHealthy ? .indigo : .red,
                title: L10n.tr("onboarding.section.hub"),
                subtitle: storageHubSubtitle
            ) {
                Text(storageHubBadgeText)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(model.storageHubHealth.isHealthy ? Color.secondary : Color.red)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3.5)
                    .background(
                        (model.storageHubHealth.isHealthy ? Color.primary : Color.red).opacity(0.08),
                        in: Capsule()
                    )
                    .help(L10n.tr("settings.hubHelp"))
            }

            Divider().padding(.leading, 48)

            SettingsRow(
                icon: "arrow.triangle.2.circlepath",
                iconColor: .teal,
                title: L10n.tr("menu.syncTelegram"),
                subtitle: "\(L10n.filesCount(model.storageStats.totalFiles)) · \(ByteCountFormatter.string(fromByteCount: model.storageStats.totalCloudBytes, countStyle: .file))"
            ) {
                Button {
                    Task { await model.syncNow() }
                } label: {
                    if model.isSyncingManifest {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(L10n.tr("settings.syncBtn"))
                    }
                }
                .buttonStyle(.bordered)
                .disabled(model.isSyncingManifest)
            }

            Divider().padding(.leading, 48)

            SettingsRow(
                icon: "power",
                iconColor: model.autostartRequiresApproval ? .orange : .gray,
                title: L10n.tr("settings.launchAtLogin"),
                subtitle: model.autostartRequiresApproval
                    ? L10n.tr("settings.launchAtLoginApproval")
                    : L10n.tr("settings.launchAtLoginSub")
            ) {
                Toggle("", isOn: Binding(
                    get: { model.autostartEnabled },
                    set: { model.setAutostart($0) }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
            }
        }
    }

    private var storageHubBadgeText: String {
        switch model.storageHubHealth {
        case .unknown:
            return L10n.tr("settings.hubBadge.checking")
        case .healthy(_, let isSaved):
            return isSaved ? L10n.tr("settings.hubBadge.saved") : L10n.tr("settings.hubBadge.private")
        case .outsidersDetected:
            return L10n.tr("settings.hubBadge.extraMembers")
        case .channelBecamePublic:
            return L10n.tr("settings.hubBadge.public")
        case .channelDeletedOrInaccessible:
            return L10n.tr("settings.hubBadge.unavailable")
        }
    }

    private var storageHubSubtitle: String {
        switch model.storageHubHealth {
        case .unknown:
            return L10n.tr("settings.hubSub.checking")
        case .healthy(let title, let isSaved):
            return isSaved ? L10n.tr("hub.savedMessages") : L10n.tr("settings.hubSub.onlyYou", title)
        case .outsidersDetected(let title, let count):
            return L10n.tr("settings.hubSub.extraMembersWarn", title, Int64(count))
        case .channelBecamePublic(let title, let username):
            return L10n.tr("settings.hubSub.publicWarn", title, username)
        case .channelDeletedOrInaccessible:
            return L10n.tr("settings.hubSub.deleted")
        }
    }

    private var storageHubAlertBanner: some View {
        let isDeleted = model.storageHubHealth.isInaccessible
        let accent: Color = .red
        let copy: (title: String, detail: String) = {
            switch model.storageHubHealth {
            case .outsidersDetected(let name, let count):
                let e2eeNote = model.isE2EEEnabled
                    ? L10n.tr("settings.hubAlert.e2eeOn")
                    : L10n.tr("settings.hubAlert.e2eeOff")
                return (
                    L10n.tr("settings.hubAlert.extraTitle", name),
                    L10n.tr("settings.hubAlert.extraBody", Int64(count), e2eeNote)
                )
            case .channelBecamePublic(let name, let username):
                return (
                    L10n.tr("settings.hubAlert.publicTitle", name, username),
                    L10n.tr("settings.hubAlert.publicBody")
                )
            case .channelDeletedOrInaccessible(let name):
                let title = name.map { L10n.tr("settings.hubAlert.deletedTitleNamed", $0) }
                    ?? L10n.tr("settings.hubAlert.deletedTitleAnon")
                return (
                    title,
                    L10n.tr("settings.hubAlert.deletedBody")
                )
            default:
                return ("", "")
            }
        }()

        return HStack(spacing: 12) {
            Image(systemName: isDeleted ? "xmark.octagon.fill" : "exclamationmark.shield.fill")
                .font(.system(size: 18))
                .foregroundStyle(accent)

            VStack(alignment: .leading, spacing: 2) {
                Text(copy.title)
                    .font(.system(size: 12.5, weight: .semibold))
                Text(copy.detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                Button(L10n.tr("common.check")) {
                    Task { await model.refreshStorageHubHealth() }
                }
                .buttonStyle(.bordered)

                Button(L10n.tr("common.signOutEllipsis")) {
                    confirmLogout = true
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(accent.opacity(colorScheme == .dark ? 0.16 : 0.10))
    }

    private func updateAvailableBanner(_ update: AvailableAppUpdate) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 18))
                .foregroundStyle(Color.accentColor)

            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.tr("settings.updateBannerTitle", update.version.description))
                    .font(.system(size: 12.5, weight: .semibold))
                Text(L10n.tr("settings.updateBannerDesc", model.config.appVersion))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Button(L10n.tr("settings.detailsEllipsis")) {
                model.showUpdateSheet = true
            }
            .buttonStyle(.bordered)

            Button {
                Task { await model.installAvailableUpdate() }
            } label: {
                if case .downloading(_, let p) = model.updateState {
                    Text("\(Int(p * 100))%")
                        .monospacedDigit()
                } else if model.updateState.isBusy {
                    ProgressView().controlSize(.small)
                } else {
                    Text(L10n.tr("common.update"))
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.updateState.isBusy)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(Color.accentColor.opacity(colorScheme == .dark ? 0.16 : 0.08))
    }

    // MARK: - App Updates Section

    private var updatesSection: some View {
        SettingsGroup(
            title: L10n.tr("settings.updatesSection"),
            footer: L10n.tr("settings.updatesFooter")
        ) {
            SettingsRow(
                icon: "arrow.down.app.fill",
                iconColor: .blue,
                title: L10n.tr("settings.versionTitle", model.config.appVersion),
                subtitle: updateStatusSubtitle
            ) {
                HStack(spacing: 8) {
                    if model.updateState.availableUpdate != nil {
                        Button(L10n.tr("common.updateEllipsis")) {
                            model.showUpdateSheet = true
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    Button {
                        Task { await model.checkForUpdates(manual: true) }
                    } label: {
                        if case .checking = model.updateState {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(L10n.tr("common.check"))
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.updateState.isBusy)
                }
            }

            Divider().padding(.leading, 48)

            SettingsRow(
                icon: "bell.badge.fill",
                iconColor: .indigo,
                title: L10n.tr("settings.autoCheckUpdates"),
                subtitle: L10n.tr("settings.autoCheckUpdatesSub")
            ) {
                Toggle("", isOn: Binding(
                    get: { model.autoCheckUpdates },
                    set: { model.setAutoCheckUpdates($0) }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
            }

            Divider().padding(.leading, 48)

            SettingsRow(
                icon: "sparkles",
                iconColor: .teal,
                title: L10n.tr("settings.autoInstallUpdates"),
                subtitle: L10n.tr("settings.autoInstallUpdatesSub")
            ) {
                Toggle("", isOn: Binding(
                    get: { model.autoInstallUpdates },
                    set: { model.setAutoInstallUpdates($0) }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
            }
        }
    }

    private var updateStatusSubtitle: String {
        switch model.updateState {
        case .idle:
            return L10n.tr("settings.updateState.idle")
        case .checking:
            return L10n.tr("settings.updateState.checking")
        case .upToDate:
            return L10n.tr("settings.updateState.upToDate")
        case .available(let u):
            return L10n.tr("menubar.updateAvailable", u.version.description)
        case .downloading(let u, let progress):
            return L10n.tr("settings.updateState.downloading", u.version.description, Int64(progress * 100))
        case .verifying(let u):
            return L10n.tr("settings.updateState.verifying", u.version.description)
        case .installing(let u):
            return L10n.tr("settings.updateState.installing", u.version.description)
        case .failed(let msg):
            return msg
        }
    }

    private var finderStatusSubtitle: String {
        switch model.fileProviderStatus {
        case .enabled: return L10n.tr("settings.fpStatus.enabled")
        case .needsUserApproval: return L10n.tr("settings.fpStatus.approval")
        case .notRegistered: return L10n.tr("settings.fpStatus.notRegistered")
        }
    }

    // MARK: - Storage & Speed

    private var storageSection: some View {
        @Bindable var bindable = model
        let cacheFraction = min(1.0, Double(model.storageStats.cachedBytes) / max(1.0, model.maxCacheGB * 1024 * 1024 * 1024))

        return SettingsGroup(
            title: L10n.tr("settings.cacheSection"),
            footer: L10n.tr("settings.cacheFooter")
        ) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(L10n.tr("settings.localCacheTitle"))
                        .font(.system(size: 13, weight: .medium))
                    Spacer()
                    Text(L10n.tr("settings.cacheUsageOfGB", ByteCountFormatter.string(fromByteCount: model.storageStats.cachedBytes, countStyle: .file), Int64(model.maxCacheGB)))
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.08))
                        Capsule()
                            .fill(Color.accentColor)
                            .frame(width: max(cacheFraction > 0 ? 6 : 0, geo.size.width * cacheFraction))
                            .animation(.snappy(duration: 0.35), value: cacheFraction)
                    }
                }
                .frame(height: 6)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider().padding(.leading, 14)

            SettingsRow(
                icon: "internaldrive.fill",
                iconColor: .orange,
                title: L10n.tr("settings.cacheLimitTitle"),
                subtitle: L10n.tr("settings.cacheLimitSub")
            ) {
                HStack(spacing: 10) {
                    Stepper(L10n.tr("settings.gbValue", Int64(model.maxCacheGB)), value: $bindable.maxCacheGB, in: 1...100, step: 1)
                        .onChange(of: model.maxCacheGB) { _, _ in
                            model.scheduleSavePerformanceSettings(cacheLimitChanged: true)
                        }
                    Button(L10n.tr("common.clear")) {
                        Task { await model.clearLocalCache() }
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.storageStats.cachedBytes == 0)
                }
            }

            Divider().padding(.leading, 48)

            SettingsRow(
                icon: "arrow.up.arrow.down",
                iconColor: .indigo,
                title: L10n.tr("settings.streamsTitle"),
                subtitle: L10n.tr("settings.streamsSub")
            ) {
                Stepper("\(model.maxConcurrentChunks)", value: $bindable.maxConcurrentChunks, in: 1...8)
                    .onChange(of: model.maxConcurrentChunks) { _, _ in
                        model.scheduleSavePerformanceSettings(cacheLimitChanged: false)
                    }
            }

            Divider().padding(.leading, 48)

            SettingsRow(
                icon: "square.split.2x2.fill",
                iconColor: .teal,
                title: L10n.tr("settings.chunkSizeTitle"),
                subtitle: L10n.tr("settings.chunkSizeSub")
            ) {
                Picker("", selection: Binding(
                    get: {
                        let valid = chunkPresets.map(\.gb)
                        if valid.contains(model.customChunkLimitGB) {
                            return model.customChunkLimitGB
                        }
                        return valid.last ?? 1.9
                    },
                    set: { newVal in
                        model.customChunkLimitGB = newVal
                        model.scheduleSavePerformanceSettings(cacheLimitChanged: false)
                    }
                )) {
                    ForEach(chunkPresets, id: \.gb) { preset in
                        Text(preset.label).tag(preset.gb)
                    }
                }
                .labelsHidden()
                .frame(width: 170)
            }
        }
    }

    // MARK: - Encryption (E2EE)

    private var encryptionSection: some View {
        SettingsGroup(
            title: L10n.tr("settings.e2eeSection"),
            footer: L10n.tr("settings.e2eeFooter")
        ) {
            SettingsRow(
                icon: "lock.fill",
                iconColor: .green,
                title: L10n.tr("settings.e2eeRowTitle"),
                subtitle: model.isE2EEEnabled ? L10n.tr("settings.e2eeEnabledSub") : L10n.tr("settings.e2eeDisabledSub")
            ) {
                Toggle("", isOn: Binding(
                    get: { model.isE2EEEnabled },
                    set: { val in Task { await model.setE2EEEnabled(val) } }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
            }

            Divider().padding(.leading, 48)

            SettingsRow(
                icon: "key.fill",
                iconColor: .yellow,
                title: L10n.tr("settings.recoveryKeyTitle"),
                subtitle: L10n.tr("settings.recoveryKeySub")
            ) {
                HStack(spacing: 8) {
                    if model.keychain.hasMasterKey() {
                        Button(L10n.tr("settings.revealTouchID")) {
                            Task {
                                let key = await model.revealRecoveryKeyWithTouchID()
                                withAnimation(.snappy(duration: 0.25)) {
                                    revealedKey = key
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                    } else {
                        Button(L10n.tr("settings.generateKey")) {
                            try? model.setupE2EEKey()
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    Button(L10n.tr("settings.importEllipsis")) {
                        showImportKeySheet = true
                    }
                    .buttonStyle(.bordered)
                }
            }

            if let revealedKey {
                Divider().padding(.leading, 14)
                HStack(spacing: 10) {
                    Text(revealedKey)
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                    Spacer()
                    Button(L10n.tr("common.copy")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(revealedKey, forType: .string)
                        model.showBanner(L10n.tr("banner.keyCopied"))
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.1 : 0.07), lineWidth: 1)
            )
    }
}

struct RecoveryKeySheet: View {
    let recoveryKey: String
    let onClose: () -> Void
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(L10n.tr("settings.recoverySheetTitle"), systemImage: "key.fill")
                .font(.title3.bold())
            Text(L10n.tr("settings.recoverySheetDesc"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(recoveryKey)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Button(copied ? L10n.tr("common.copied") : L10n.tr("settings.copyKey")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(recoveryKey, forType: .string)
                    withAnimation { copied = true }
                }
                .buttonStyle(.bordered)
                Spacer()
                Button(L10n.tr("common.done")) { onClose() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(width: 500)
    }
}

// MARK: - Apple System Settings Building Blocks

private struct SettingsGroup<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    let footer: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 12)

            VStack(spacing: 0) {
                content
            }
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.1 : 0.07), lineWidth: 1)
                    )
            )

            if let footer {
                Text(footer)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.top, 2)
            }
        }
    }
}

private struct SettingsRow<Accessory: View>: View {
    let icon: String
    let iconColor: Color
    let title: String
    let subtitle: String?
    @ViewBuilder let accessory: Accessory

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(iconColor.gradient)
                    .frame(width: 28, height: 28)
                Image(systemName: icon)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 12)

            accessory
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }
}

private struct UpdateDetailsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let update: AvailableAppUpdate

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image("BrandLogo")
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    Text(update.title)
                        .font(.system(size: 16, weight: .semibold))
                    HStack(spacing: 6) {
                        Text("\(model.config.appVersion) → \(update.version.description)")
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundStyle(Color.accentColor)
                        if let asset = update.zipAsset ?? update.dmgAsset, asset.size > 0 {
                            Text("· \(ByteCountFormatter.string(fromByteCount: asset.size, countStyle: .file))")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer()
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.tr("settings.whatsNew"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                ScrollView {
                    Text(Self.formattedReleaseNotes(update.releaseNotes))
                        .font(.system(size: 12.5))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 200)
                .padding(12)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if case .downloading(_, let progress) = model.updateState {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(L10n.tr("settings.updateDownloading"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(Int(progress * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    ProgressView(value: progress)
                }
            } else if case .verifying = model.updateState {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L10n.tr("settings.updateVerifying"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if case .installing = model.updateState {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L10n.tr("settings.updateInstalling"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                Button(L10n.tr("settings.skipVersion")) {
                    model.skipAvailableUpdate()
                }
                .buttonStyle(.bordered)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(model.updateState.isBusy)

                Button("GitHub") {
                    NSWorkspace.shared.open(update.releasePageURL)
                }
                .buttonStyle(.bordered)
                .fixedSize(horizontal: true, vertical: false)

                Spacer(minLength: 12)

                Button(L10n.tr("common.later")) {
                    dismiss()
                }
                .buttonStyle(.bordered)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(model.updateState.isBusy)

                Button(update.canAutoInstall ? L10n.tr("settings.updateAndRelaunch") : L10n.tr("settings.downloadOnGitHub")) {
                    Task { await model.installAvailableUpdate() }
                }
                .buttonStyle(.borderedProminent)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(model.updateState.isBusy)
            }
        }
        .padding(22)
        .frame(minWidth: 540)
    }

    private static func formattedReleaseNotes(_ raw: String) -> AttributedString {
        // Strip HTML comments (e.g. GitHub's "<!-- Release notes generated using ... -->")
        let withoutComments = raw.replacingOccurrences(
            of: "<!--([\\s\\S]*?)-->",
            with: "",
            options: .regularExpression
        )
        // Normalize markdown headings ("### Title" -> "**Title**") and blockquotes ("> text" -> "text")
        // so inline Markdown rendering presents crisp, readable paragraphs.
        let normalizedLines = withoutComments
            .components(separatedBy: .newlines)
            .map { line -> String in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("### ") {
                    return "**\(trimmed.dropFirst(4))**"
                } else if trimmed.hasPrefix("## ") {
                    return "**\(trimmed.dropFirst(3))**"
                } else if trimmed.hasPrefix("# ") {
                    return "**\(trimmed.dropFirst(2))**"
                } else if trimmed.hasPrefix("> ") {
                    return String(trimmed.dropFirst(2))
                }
                return line
            }
            .joined(separator: "\n")
            .replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if let parsed = try? AttributedString(
            markdown: normalizedLines,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        ) {
            return parsed
        }
        return AttributedString(normalizedLines)
    }
}

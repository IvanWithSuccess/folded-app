import AppKit
import FoldedCore
import SwiftUI

struct MirrorsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme

    @State private var localSetupTarget: IdentifiableURL?
    @State private var showCloudToLocalSheet = false
    @State private var editingRule: MirrorRuleRecord?
    @State private var editSyncMode: MirrorSyncMode = .twoWay
    @State private var editKeepHistory = true
    @State private var editIgnorePatterns = ""
    @State private var rulePendingDelete: MirrorRuleRecord?
    @State private var versionsBrowserRule: MirrorRuleRecord?

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                mirrorsSection
            }
            .frame(maxWidth: 660)
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            model.reloadMirrors()
        }
        .sheet(item: $localSetupTarget) { target in
            LocalToCloudMirrorSheet(localURL: target.url)
                .environment(model)
        }
        .sheet(isPresented: $showCloudToLocalSheet) {
            CloudToLocalMirrorSheet()
                .environment(model)
        }
        .sheet(item: $editingRule) { rule in
            editRuleSheet(rule: rule)
        }
        .sheet(item: $versionsBrowserRule) { rule in
            MirrorVersionsBrowserSheet(rule: rule)
                .environment(model)
        }
        .alert(L10n.tr("mirrors.deleteAlertTitle"), isPresented: Binding(
            get: { rulePendingDelete != nil },
            set: { if !$0 { rulePendingDelete = nil } }
        )) {
            Button(L10n.tr("common.cancel"), role: .cancel) { rulePendingDelete = nil }
            Button(L10n.tr("mirrors.deleteRule"), role: .destructive) {
                if let rule = rulePendingDelete {
                    rulePendingDelete = nil
                    Task { await model.deleteMirrorRule(rule) }
                }
            }
        } message: {
            Text(L10n.tr("mirrors.deleteAlertDesc"))
        }
    }

    // MARK: - Unified Apple System Settings Section

    private var mirrorsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Text(L10n.tr("mirrors.title"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 12)

                Spacer()

                if !model.mirrorRules.isEmpty {
                    addMirrorMenuButton
                }
            }

            if model.mirrorRules.isEmpty {
                emptyMirrorsCard
                    .transition(.opacity)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(model.mirrorRules.enumerated()), id: \.element.id) { index, rule in
                        mirrorRuleRow(rule)
                            .transition(.asymmetric(
                                insertion: .opacity.combined(with: .scale(scale: 0.99)),
                                removal: .opacity
                            ))

                        if index < model.mirrorRules.count - 1 {
                            Divider()
                                .padding(.leading, 54)
                        }
                    }
                }
                .background(groupCardBackground)
                .animation(.spring(response: 0.3, dampingFraction: 0.86), value: model.mirrorRules)
            }

            Text(L10n.tr("mirrors.subtitle"))
                .font(.system(size: 11.5))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.top, 2)
        }
    }

    private var addMirrorMenuButton: some View {
        Menu {
            Button {
                pickLocalFolderForMirror()
            } label: {
                Label(L10n.tr("mirrors.macToCloud"), systemImage: "laptopcomputer.and.arrow.down")
            }

            Button {
                showCloudToLocalSheet = true
            } label: {
                Label(L10n.tr("mirrors.cloudToMac"), systemImage: "icloud.and.arrow.down")
            }
        } label: {
            Label(L10n.tr("mirrors.add"), systemImage: "plus")
        }
        .menuStyle(.borderedButton)
        .controlSize(.small)
        .fixedSize()
    }

    private var emptyMirrorsCard: some View {
        VStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.accentColor.gradient)
                    .frame(width: 44, height: 44)
                Image(systemName: "folder.badge.gearshape")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(spacing: 4) {
                Text(L10n.tr("mirrors.emptyTitle"))
                    .font(.system(size: 14, weight: .semibold))
                Text(L10n.tr("mirrors.emptyDesc"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button {
                    pickLocalFolderForMirror()
                } label: {
                    Label(L10n.tr("mirrors.macToCloud"), systemImage: "folder.badge.plus")
                }
                .buttonStyle(.borderedProminent)

                Button {
                    showCloudToLocalSheet = true
                } label: {
                    Label(L10n.tr("mirrors.cloudToMac"), systemImage: "icloud.and.arrow.down")
                }
                .buttonStyle(.bordered)
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.vertical, 34)
        .background(groupCardBackground)
    }

    private var groupCardBackground: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.1 : 0.07), lineWidth: 1)
            )
    }

    // MARK: - Edit Rule Sheet

    private func editRuleSheet(rule: MirrorRuleRecord) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L10n.tr("mirrors.editTitle", Self.friendlyFolderName(for: rule.localPath)))
                .font(.headline)

            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.tr("mirrors.syncMode"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Picker("", selection: $editSyncMode) {
                    ForEach(MirrorSyncMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .labelsHidden()
                Text(
                    editSyncMode == .twoWay
                        ? L10n.tr("mirrors.editTwoWayDesc")
                        : L10n.tr("mirrors.editUploadOnlyDesc")
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Toggle(L10n.tr("mirrors.keepHistory"), isOn: $editKeepHistory)
                .font(.system(size: 12.5))

            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.tr("mirrors.ignorePatterns"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TextField(".DS_Store, .git, *.tmp", text: $editIgnorePatterns)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
            }

            HStack {
                Spacer()
                Button(L10n.tr("common.cancel")) { editingRule = nil }
                Button(L10n.tr("common.save")) {
                    var updated = rule
                    updated.syncMode = editSyncMode
                    updated.keepHistory = editKeepHistory
                    updated.ignorePatterns = editIgnorePatterns
                    editingRule = nil
                    Task { await model.updateMirrorRule(updated) }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 460)
    }

    // MARK: - Mirror Rule Row (Unified Apple SettingsRow Grammar)

    private func mirrorRuleRow(_ rule: MirrorRuleRecord) -> some View {
        let runtime = model.mirrorRuntimeStatuses[rule.id] ?? (rule.enabled ? MirrorRuntimeStatus(state: .watching, detail: L10n.tr("mirror.status.watching"), pendingCount: 0) : .paused)
        let stats = model.mirrorFolderStats[rule.id]
        let folderName = Self.friendlyFolderName(for: rule.localPath)
        let cloudName = model.mirrorCloudDisplayNames[rule.remoteFolderID] ?? L10n.tr("common.cloudFolder")
        let iconSpec = rowIconSpec(for: rule, runtime: runtime)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                // Standard 28×28 Apple System Settings gradient squircle icon
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(iconSpec.color.gradient)
                        .frame(width: 28, height: 28)
                    Image(systemName: iconSpec.symbol)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .opacity(rule.enabled ? 1.0 : 0.55)

                // Clean 2-line Apple Settings typography
                VStack(alignment: .leading, spacing: 2.5) {
                    HStack(spacing: 7) {
                        Text(folderName)
                            .font(.system(size: 13, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)

                        inlineStatusIndicator(runtime)
                    }

                    Text(metaSummaryLine(rule: rule, cloudName: cloudName, stats: stats))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .help("\(abbreviatePath(rule.localPath))  →  \(cloudName)")

                Spacer(minLength: 12)

                // Minimal native controls: Versions button (if enabled) + Switch + Actions menu
                HStack(spacing: 8) {
                    if rule.keepHistory {
                        Button(L10n.tr("versions.buttonEllipsis")) {
                            versionsBrowserRule = rule
                        }
                        .buttonStyle(.bordered)
                        .fixedSize()
                    }

                    Toggle("", isOn: Binding(
                        get: { rule.enabled },
                        set: { _ in Task { await model.toggleMirrorRule(rule) } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)

                    Menu {
                        Button {
                            Task { await model.mirrorEngine.triggerInitialScan(for: rule) }
                        } label: {
                            Label(L10n.tr("mirrors.helpSyncNow"), systemImage: "arrow.triangle.2.circlepath")
                        }
                        .disabled(!rule.enabled || runtime.state == .syncing || runtime.state == .cloudTrashed)

                        Button {
                            editSyncMode = rule.syncMode
                            editKeepHistory = rule.keepHistory
                            editIgnorePatterns = rule.ignorePatterns
                            editingRule = rule
                        } label: {
                            Label(L10n.tr("mirrors.helpOptions"), systemImage: "slider.horizontal.3")
                        }

                        Button {
                            versionsBrowserRule = rule
                        } label: {
                            Label(L10n.tr("versions.title"), systemImage: "clock.arrow.circlepath")
                        }

                        Divider()

                        Button {
                            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: rule.localPath)
                        } label: {
                            Label(L10n.tr("mirrors.localFolder"), systemImage: "folder")
                        }

                        Button {
                            Task { await model.revealMirrorCloudFolderInFinder(rule) }
                        } label: {
                            Label(L10n.tr("mirrors.inCloudFinder"), systemImage: "icloud")
                        }

                        Divider()

                        Button(role: .destructive) {
                            rulePendingDelete = rule
                        } label: {
                            Label(L10n.tr("mirrors.deleteRule"), systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .frame(width: 14, height: 14)
                    }
                    .menuStyle(.borderedButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(L10n.tr("mirrors.moreActions"))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)

            if runtime.state == .cloudTrashed {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(L10n.tr("mirrors.trashedWarning"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button(L10n.tr("common.restore")) {
                        Task { await model.restoreMirrorCloudFolder(rule) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    Button(L10n.tr("mirrors.deleteRule")) {
                        Task { await model.deleteMirrorRule(rule) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(10)
                .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.28), lineWidth: 1)
                )
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: runtime)
    }

    private func rowIconSpec(for rule: MirrorRuleRecord, runtime: MirrorRuntimeStatus) -> (symbol: String, color: Color) {
        if runtime.state == .cloudTrashed {
            return ("exclamationmark.triangle.fill", .orange)
        }
        if runtime.state == .missing {
            return ("folder.badge.questionmark", .red)
        }
        if !rule.enabled {
            return ("folder.fill", .gray)
        }
        return rule.syncMode == .twoWay
            ? ("folder.fill", .blue)
            : ("icloud.and.arrow.up.fill", .teal)
    }

    private func inlineStatusIndicator(_ status: MirrorRuntimeStatus) -> some View {
        let color: Color
        switch status.state {
        case .watching: color = .green
        case .syncing: color = .accentColor
        case .paused: color = .secondary
        case .missing: color = .red
        case .cloudTrashed: color = .orange
        }

        return HStack(spacing: 4) {
            if status.state == .syncing {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.7)
            } else {
                Circle()
                    .fill(color)
                    .frame(width: 6, height: 6)
            }
            Text(status.detail)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(status.state == .watching ? .secondary : color)
                .lineLimit(1)
        }
    }

    private func metaSummaryLine(
        rule: MirrorRuleRecord,
        cloudName: String,
        stats: DatabaseManager.FolderStats?
    ) -> String {
        var parts: [String] = [rule.syncMode.shortLabel, cloudName]
        if let stats {
            parts.append(L10n.filesCount(stats.fileCount))
            parts.append(ByteCountFormatter.string(fromByteCount: stats.totalBytes, countStyle: .file))
        }
        if let last = rule.lastSyncAt {
            parts.append(
                Date(timeIntervalSince1970: TimeInterval(last))
                    .formatted(date: .abbreviated, time: .shortened)
            )
        }
        return parts.joined(separator: " · ")
    }

    static func friendlyFolderName(for localPath: String) -> String {
        let url = URL(fileURLWithPath: localPath)
        let last = url.lastPathComponent
        if last == "com~apple~CloudDocs" {
            return "iCloud Drive"
        }
        if FileManager.default.fileExists(atPath: localPath) {
            let localized = FileManager.default.displayName(atPath: localPath)
            if !localized.isEmpty && localized != "com~apple~CloudDocs" {
                return localized
            }
        }
        return last.isEmpty ? localPath : last
    }

    private func abbreviatePath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    private func pickLocalFolderForMirror() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            localSetupTarget = IdentifiableURL(url: url)
        }
    }
}

private struct IdentifiableURL: Identifiable {
    let id = UUID()
    let url: URL
}

// MARK: - Standalone Sheet 1: Local -> Cloud (Always Fresh Cloud Folder List!)

private struct LocalToCloudMirrorSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let localURL: URL

    @State private var cloudFolders: [AppModel.CloudFolderChoice] = []
    @State private var attachToExistingCloud: Bool = false
    @State private var selectedExistingCloudID: String = ""
    @State private var newRemoteName: String = ""
    @State private var syncMode: MirrorSyncMode = .twoWay
    @State private var keepHistory: Bool = true
    @State private var ignorePatterns: String = ".DS_Store,.git,node_modules,*.tmp,*.swp"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.blue.gradient)
                        .frame(width: 34, height: 34)
                    Image(systemName: "folder.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("mirrors.sheetLocalTitle"))
                        .font(.headline)
                    Text(abbreviatePath(localURL.path))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            if !cloudFolders.isEmpty {
                Picker(L10n.tr("common.cloudFolder"), selection: $attachToExistingCloud) {
                    Text(L10n.tr("mirrors.createNewCloudFolder")).tag(false)
                    Text(L10n.tr("mirrors.attachExistingCloudFolder")).tag(true)
                }
                .pickerStyle(.segmented)
            }

            if attachToExistingCloud && !cloudFolders.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.tr("mirrors.chooseCloudFolder"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Picker("", selection: $selectedExistingCloudID) {
                        ForEach(cloudFolders) { choice in
                            Text(choice.displayPath).tag(choice.folder.id)
                        }
                    }
                    .labelsHidden()
                    Text(L10n.tr("mirrors.dedupNote"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.tr("mirrors.newCloudFolderLabel"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    TextField(L10n.tr("mirrors.newCloudFolderPlaceholder"), text: $newRemoteName)
                        .textFieldStyle(.roundedBorder)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.tr("mirrors.syncMode"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Picker("", selection: $syncMode) {
                    ForEach(MirrorSyncMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .labelsHidden()
                Text(
                    syncMode == .twoWay
                        ? L10n.tr("mirrors.twoWayFullDesc")
                        : L10n.tr("mirrors.uploadOnlyFullDesc")
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Toggle(L10n.tr("mirrors.keepHistory"), isOn: $keepHistory)
                .font(.system(size: 12.5))

            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.tr("mirrors.ignorePatterns"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TextField(".DS_Store, .git, *.tmp", text: $ignorePatterns)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
            }

            HStack {
                Spacer()
                Button(L10n.tr("common.cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.tr("mirrors.startMirror")) {
                    let useExisting = attachToExistingCloud && !selectedExistingCloudID.isEmpty
                    let existingID: String? = useExisting ? selectedExistingCloudID : nil
                    let trimmed = newRemoteName.trimmingCharacters(in: .whitespacesAndNewlines)
                    let finalName = trimmed.isEmpty ? "Mirror: \(MirrorsView.friendlyFolderName(for: localURL.path))" : trimmed
                    let targetURL = localURL
                    let mode = syncMode
                    let history = keepHistory
                    let ignores = ignorePatterns
                    dismiss()
                    Task {
                        await model.addMirrorRule(
                            localURL: targetURL,
                            remoteFolderName: finalName,
                            existingRemoteFolderID: existingID,
                            syncMode: mode,
                            keepHistory: history,
                            ignorePatterns: ignores
                        )
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 470)
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: attachToExistingCloud)
        .onAppear {
            newRemoteName = "Mirror: \(MirrorsView.friendlyFolderName(for: localURL.path))"
            cloudFolders = model.listAvailableCloudFolders()
            selectedExistingCloudID = cloudFolders.first?.folder.id ?? ""
        }
    }

    private func abbreviatePath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }
}

// MARK: - Standalone Sheet 2: Cloud -> Local (Always Loads Fresh Folders + Sync Button!)

private struct CloudToLocalMirrorSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var cloudFolders: [AppModel.CloudFolderChoice] = []
    @State private var chosenCloudFolderID: String = ""
    @State private var chosenLocalParentURL: URL? = nil
    @State private var createSubfolderLocally: Bool = true
    @State private var syncMode: MirrorSyncMode = .twoWay
    @State private var keepHistory: Bool = true
    @State private var ignorePatterns: String = ".DS_Store,.git,node_modules,*.tmp,*.swp"
    @State private var isRefreshing: Bool = false

    private var selectedCloud: AppModel.CloudFolderChoice? {
        cloudFolders.first { $0.folder.id == chosenCloudFolderID }
    }

    private var previewLocalPath: String {
        guard let base = chosenLocalParentURL else { return L10n.tr("common.notSelected") }
        let full = (createSubfolderLocally && selectedCloud != nil)
            ? base.appendingPathComponent(selectedCloud!.folder.name).path
            : base.path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return full.hasPrefix(home) ? "~" + full.dropFirst(home.count) : full
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.accentColor.gradient)
                        .frame(width: 34, height: 34)
                    Image(systemName: "icloud.and.arrow.down.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("mirrors.sheetCloudTitle"))
                        .font(.headline)
                    Text(L10n.tr("mirrors.sheetCloudSubtitle"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    refreshFolders(pullFromTelegram: true)
                } label: {
                    if isRefreshing {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .buttonStyle(.bordered)
                .help(L10n.tr("mirrors.refreshCloudFoldersHelp"))
                .disabled(isRefreshing)
            }

            if cloudFolders.isEmpty {
                ContentUnavailableView(
                    L10n.tr("mirrors.noCloudFoldersTitle"),
                    systemImage: "folder",
                    description: Text(L10n.tr("mirrors.noCloudFoldersDesc"))
                )
                .frame(height: 150)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.tr("mirrors.cloudFolderCount", Int64(cloudFolders.count)))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Picker("", selection: $chosenCloudFolderID) {
                        ForEach(cloudFolders) { choice in
                            Text(choice.displayPath).tag(choice.folder.id)
                        }
                    }
                    .labelsHidden()
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.tr("mirrors.saveLocationMac"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Text(previewLocalPath)
                            .font(.system(size: 12))
                            .foregroundStyle(chosenLocalParentURL == nil ? .secondary : .primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
                            )
                        Button(L10n.tr("common.chooseEllipsis")) {
                            let panel = NSOpenPanel()
                            panel.canChooseFiles = false
                            panel.canChooseDirectories = true
                            panel.canCreateDirectories = true
                            panel.allowsMultipleSelection = false
                            if panel.runModal() == .OK, let url = panel.url {
                                chosenLocalParentURL = url
                            }
                        }
                        .buttonStyle(.bordered)
                    }

                    Toggle(L10n.tr("mirrors.createSubfolderToggle", selectedCloud?.folder.name ?? L10n.tr("common.folder")), isOn: $createSubfolderLocally)
                        .font(.system(size: 12))
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.tr("mirrors.syncMode"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Picker("", selection: $syncMode) {
                        ForEach(MirrorSyncMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .labelsHidden()
                }

                Toggle(L10n.tr("mirrors.keepHistory"), isOn: $keepHistory)
                    .font(.system(size: 12.5))
            }

            HStack {
                Spacer()
                Button(L10n.tr("common.cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.tr("mirrors.connectAndDownload")) {
                    guard let base = chosenLocalParentURL, let chosen = selectedCloud else { return }
                    let targetLocal = createSubfolderLocally
                        ? base.appendingPathComponent(chosen.folder.name, isDirectory: true)
                        : base
                    let mode = syncMode
                    let history = keepHistory
                    let ignores = ignorePatterns
                    dismiss()
                    Task {
                        await model.addMirrorRule(
                            localURL: targetLocal,
                            remoteFolderName: chosen.folder.name,
                            existingRemoteFolderID: chosen.folder.id,
                            syncMode: mode,
                            keepHistory: history,
                            ignorePatterns: ignores
                        )
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(chosenLocalParentURL == nil || selectedCloud == nil)
            }
        }
        .padding(22)
        .frame(width: 490)
        .animation(.spring(response: 0.3, dampingFraction: 0.86), value: cloudFolders.count)
        .onAppear {
            if chosenLocalParentURL == nil {
                chosenLocalParentURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            }
            refreshFolders(pullFromTelegram: false)
        }
    }

    private func refreshFolders(pullFromTelegram: Bool) {
        let localList = model.listAvailableCloudFolders()
        cloudFolders = localList
        if !cloudFolders.contains(where: { $0.folder.id == chosenCloudFolderID }) {
            chosenCloudFolderID = cloudFolders.first?.folder.id ?? ""
        }
        if pullFromTelegram || localList.isEmpty {
            isRefreshing = true
            Task {
                _ = try? await model.manifestSync.pullManifest()
                let updated = model.listAvailableCloudFolders()
                cloudFolders = updated
                if !updated.contains(where: { $0.folder.id == chosenCloudFolderID }) {
                    chosenCloudFolderID = updated.first?.folder.id ?? ""
                }
                isRefreshing = false
            }
        }
    }
}

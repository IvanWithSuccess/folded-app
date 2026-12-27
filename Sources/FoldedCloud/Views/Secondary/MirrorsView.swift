import AppKit
import FoldedCore
import SwiftUI

struct MirrorsView: View {
    @Environment(AppModel.self) private var model

    @State private var localSetupTarget: IdentifiableURL?
    @State private var showCloudToLocalSheet = false
    @State private var editingRule: MirrorRuleRecord?
    @State private var editSyncMode: MirrorSyncMode = .twoWay
    @State private var editKeepHistory = true
    @State private var editIgnorePatterns = ""
    @State private var rulePendingDelete: MirrorRuleRecord?
    @State private var versionsBrowserRule: MirrorRuleRecord?

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Зеркала папок Mac")
                        .font(.system(size: 14, weight: .semibold))
                    Text("Синхронизация папок Mac ↔ Облако (без удаления файлов, с защитой от конфликтов по SHA-256).")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()

                Menu {
                    Button {
                        pickLocalFolderForMirror()
                    } label: {
                        Label("С Mac в облако…", systemImage: "laptopcomputer.and.arrow.down")
                    }

                    Button {
                        showCloudToLocalSheet = true
                    } label: {
                        Label("Из облака на Mac…", systemImage: "icloud.and.arrow.down")
                    }
                } label: {
                    Label("Добавить зеркало", systemImage: "plus")
                }
                .menuStyle(.borderedButton)
                .fixedSize()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            if model.mirrorRules.isEmpty {
                ContentUnavailableView {
                    Label("Зеркала не настроены", systemImage: "folder.badge.gearshape")
                } description: {
                    Text("Свяжите локальную папку на Mac с папкой в Folded Cloud — или выгрузите существующую облачную папку на этот MacBook для работы с нескольких компьютеров.")
                } actions: {
                    HStack(spacing: 10) {
                        Button {
                            pickLocalFolderForMirror()
                        } label: {
                            Label("С Mac в облако…", systemImage: "folder.badge.plus")
                        }
                        .buttonStyle(.borderedProminent)

                        Button {
                            showCloudToLocalSheet = true
                        } label: {
                            Label("Из облака на Mac…", systemImage: "icloud.and.arrow.down")
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
            } else {
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(model.mirrorRules) { rule in
                            mirrorRuleCard(rule)
                                .transition(.asymmetric(
                                    insertion: .opacity.combined(with: .scale(scale: 0.98)),
                                    removal: .opacity
                                ))
                        }
                    }
                    .padding(18)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(.spring(response: 0.32, dampingFraction: 0.86), value: model.mirrorRules)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
        .alert("Удалить правило зеркала?", isPresented: Binding(
            get: { rulePendingDelete != nil },
            set: { if !$0 { rulePendingDelete = nil } }
        )) {
            Button("Отмена", role: .cancel) { rulePendingDelete = nil }
            Button("Удалить правило", role: .destructive) {
                if let rule = rulePendingDelete {
                    rulePendingDelete = nil
                    Task { await model.deleteMirrorRule(rule) }
                }
            }
        } message: {
            Text("Синхронизация папки будет остановлена. Локальные файлы на MacBook и файлы в облаке останутся нетронутыми.")
        }
    }

    // MARK: - Edit Rule Sheet

    private func editRuleSheet(rule: MirrorRuleRecord) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Параметры зеркала «\(URL(fileURLWithPath: rule.localPath).lastPathComponent)»")
                .font(.headline)

            VStack(alignment: .leading, spacing: 6) {
                Text("Режим синхронизации")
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
                        ? "Двусторонняя синхронизация (добавление и обновление без удаления файлов)."
                        : "Только односторонняя выгрузка изменений с этого Mac в облако."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Toggle("Сохранять историю версий при изменении файлов", isOn: $editKeepHistory)
                .font(.system(size: 12.5))

            VStack(alignment: .leading, spacing: 6) {
                Text("Игнорировать файлы (через запятую)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TextField(".DS_Store, .git, *.tmp", text: $editIgnorePatterns)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
            }

            HStack {
                Spacer()
                Button("Отмена") { editingRule = nil }
                Button("Сохранить") {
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

    // MARK: - Mirror Rule Card

    private func mirrorRuleCard(_ rule: MirrorRuleRecord) -> some View {
        let runtime = model.mirrorRuntimeStatuses[rule.id] ?? (rule.enabled ? MirrorRuntimeStatus(state: .watching, detail: "Отслеживается", pendingCount: 0) : .paused)
        let stats = model.mirrorFolderStats[rule.id]
        let folderName = URL(fileURLWithPath: rule.localPath).lastPathComponent
        let cloudName = model.cloudFolderDisplayName(for: rule.remoteFolderID)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                Image(nsImage: NSWorkspace.shared.icon(for: .folder))
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 34, height: 34)
                    .opacity(rule.enabled ? 1.0 : 0.55)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(folderName)
                            .font(.system(size: 13, weight: .semibold))
                        statusPill(runtime)
                        Label(rule.syncMode.shortLabel, systemImage: rule.syncMode.systemImage)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(rule.syncMode == .twoWay ? Color.accentColor : Color.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background((rule.syncMode == .twoWay ? Color.accentColor : Color.primary).opacity(0.08), in: Capsule())
                        if rule.keepHistory {
                            Text("Версии")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                        }
                    }

                    Text("\(abbreviatePath(rule.localPath))  →  \(cloudName)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 10)

                HStack(spacing: 8) {
                    Button {
                        Task { await model.mirrorEngine.triggerInitialScan(for: rule) }
                    } label: {
                        Image(systemName: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(.bordered)
                    .help("Синхронизировать сейчас")
                    .disabled(!rule.enabled || runtime.state == .syncing || runtime.state == .cloudTrashed)

                    Button {
                        editSyncMode = rule.syncMode
                        editKeepHistory = rule.keepHistory
                        editIgnorePatterns = rule.ignorePatterns
                        editingRule = rule
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    .buttonStyle(.bordered)
                    .help("Параметры зеркала")

                    Toggle("", isOn: Binding(
                        get: { rule.enabled },
                        set: { _ in Task { await model.toggleMirrorRule(rule) } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)

                    Button(role: .destructive) {
                        rulePendingDelete = rule
                    } label: {
                        Image(systemName: "trash")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Удалить правило зеркала")
                }
            }

            if runtime.state == .cloudTrashed {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("Облачная папка перемещена в Корзину Finder. Синхронизация на паузе, локальные файлы на Mac не затронуты.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("Восстановить") {
                        Task { await model.restoreMirrorCloudFolder(rule) }
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Удалить правило") {
                        Task { await model.deleteMirrorRule(rule) }
                    }
                    .buttonStyle(.bordered)
                }
                .padding(10)
                .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.3), lineWidth: 1)
                )
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            Divider()

            HStack(spacing: 14) {
                if let stats {
                    Label(
                        "\(stats.fileCount) файлов · \(ByteCountFormatter.string(fromByteCount: stats.totalBytes, countStyle: .file))",
                        systemImage: "doc.on.doc"
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                }

                if let last = rule.lastSyncAt {
                    Label(
                        Date(timeIntervalSince1970: TimeInterval(last)).formatted(date: .abbreviated, time: .shortened),
                        systemImage: "clock"
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    versionsBrowserRule = rule
                } label: {
                    Label("История версий", systemImage: "clock.arrow.circlepath")
                }
                .buttonStyle(.link)
                .font(.system(size: 11))

                Button("Локальная папка") {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: rule.localPath)
                }
                .buttonStyle(.link)
                .font(.system(size: 11))

                Button("В облаке (Finder)") {
                    Task { await model.revealMirrorCloudFolderInFinder(rule) }
                }
                .buttonStyle(.link)
                .font(.system(size: 11))
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: runtime)
    }

    private func statusPill(_ status: MirrorRuntimeStatus) -> some View {
        let color: Color
        switch status.state {
        case .watching: color = .green
        case .syncing: color = .accentColor
        case .paused: color = .secondary
        case .missing: color = .red
        case .cloudTrashed: color = .orange
        }

        return HStack(spacing: 5) {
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
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(color)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(color.opacity(0.12), in: Capsule())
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
            HStack(spacing: 10) {
                Image(nsImage: NSWorkspace.shared.icon(for: .folder))
                    .resizable()
                    .frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Новое зеркало (с Mac в облако)")
                        .font(.headline)
                    Text(abbreviatePath(localURL.path))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            if !cloudFolders.isEmpty {
                Picker("Папка в облаке", selection: $attachToExistingCloud) {
                    Text("Создать новую папку").tag(false)
                    Text("Связать с существующей").tag(true)
                }
                .pickerStyle(.segmented)
            }

            if attachToExistingCloud && !cloudFolders.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Выберите папку в Folded Cloud")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Picker("", selection: $selectedExistingCloudID) {
                        ForEach(cloudFolders) { choice in
                            Text(choice.displayPath).tag(choice.folder.id)
                        }
                    }
                    .labelsHidden()
                    Text("Совпадающие файлы не будут перекачиваться заново (сверка по SHA-256).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Название новой папки в Folded Cloud")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    TextField("Название папки в облаке", text: $newRemoteName)
                        .textFieldStyle(.roundedBorder)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Режим синхронизации")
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
                        ? "Добавляет и обновляет файлы в обе стороны. Удаления не стирают файлы на других устройствах."
                        : "Только загружает новые и изменённые файлы с этого Mac в облако."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Toggle("Сохранять историю версий при изменении файлов", isOn: $keepHistory)
                .font(.system(size: 12.5))

            VStack(alignment: .leading, spacing: 6) {
                Text("Игнорировать файлы (через запятую)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TextField(".DS_Store, .git, *.tmp", text: $ignorePatterns)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
            }

            HStack {
                Spacer()
                Button("Отмена") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Запустить зеркало") {
                    let useExisting = attachToExistingCloud && !selectedExistingCloudID.isEmpty
                    let existingID: String? = useExisting ? selectedExistingCloudID : nil
                    let trimmed = newRemoteName.trimmingCharacters(in: .whitespacesAndNewlines)
                    let finalName = trimmed.isEmpty ? "Mirror: \(localURL.lastPathComponent)" : trimmed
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
            newRemoteName = "Mirror: \(localURL.lastPathComponent)"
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
        guard let base = chosenLocalParentURL else { return "Не выбрана" }
        let full = (createSubfolderLocally && selectedCloud != nil)
            ? base.appendingPathComponent(selectedCloud!.folder.name).path
            : base.path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return full.hasPrefix(home) ? "~" + full.dropFirst(home.count) : full
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "icloud.and.arrow.down")
                    .font(.system(size: 24))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Зеркало из облака на этот Mac")
                        .font(.headline)
                    Text("Скачает папку из Folded Cloud на диск и свяжет её для двусторонней работы.")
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
                .help("Обновить список облачных папок")
                .disabled(isRefreshing)
            }

            if cloudFolders.isEmpty {
                ContentUnavailableView(
                    "В облаке пока нет папок",
                    systemImage: "folder",
                    description: Text("Создайте папку в диске Folded Cloud в Finder или нажмите кнопку обновления сверху, если папки ещё синхронизируются.")
                )
                .frame(height: 150)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Папка в Folded Cloud (\(cloudFolders.count))")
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
                    Text("Куда сохранить на этом Mac")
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
                        Button("Выбрать…") {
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

                    Toggle("Создать подпапку «\(selectedCloud?.folder.name ?? "Папка")» внутри выбранной директории", isOn: $createSubfolderLocally)
                        .font(.system(size: 12))
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Режим синхронизации")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Picker("", selection: $syncMode) {
                        ForEach(MirrorSyncMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .labelsHidden()
                }

                Toggle("Сохранять историю версий при изменении файлов", isOn: $keepHistory)
                    .font(.system(size: 12.5))
            }

            HStack {
                Spacer()
                Button("Отмена") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Подключить и скачать") {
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

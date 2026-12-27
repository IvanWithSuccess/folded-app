import AppKit
import FoldedCore
import SwiftUI

/// Native macOS sheet for inspecting, previewing, exporting, and restoring historical versions of a file.
/// Accessible both via Finder right-click ("История версий Folded…") and from any Mirror card.
struct FileVersionHistoryView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let initialFile: FileRecord

    @State private var versions: [FileRecord] = []
    @State private var busyVersionID: String? = nil
    @State private var statusNote: String? = nil

    private var currentTitle: String {
        versions.first(where: \.isCurrentVersion)?.name ?? initialFile.name
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 12) {
                Image(nsImage: NSWorkspace.shared.icon(for: initialFile.resolvedUTType))
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 34, height: 34)

                VStack(alignment: .leading, spacing: 2) {
                    Text("История версий")
                        .font(.system(size: 14, weight: .semibold))
                    Text("\(currentTitle) · \(versions.count) верс.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer()

                Button("Готово") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            if versions.isEmpty {
                ContentUnavailableView(
                    "Версии не найдены",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("Для этого файла пока нет сохранённых версий.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(versions) { ver in
                            versionRow(ver)
                        }
                    }
                    .padding(16)
                }
            }

            if let statusNote {
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.secondary)
                    Text(statusNote)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(Color(nsColor: .controlBackgroundColor))
            }
        }
        .frame(width: 560, height: 420)
        .onAppear { reloadVersions() }
    }

    private func versionRow(_ ver: FileRecord) -> some View {
        let isBusy = busyVersionID == ver.id
        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(ver.isCurrentVersion ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06))
                    .frame(width: 38, height: 38)
                Text("v\(ver.versionNumber)")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(ver.isCurrentVersion ? Color.accentColor : Color.secondary)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(ver.name)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                    if ver.isCurrentVersion {
                        Text("Текущая")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.green.opacity(0.12), in: Capsule())
                    }
                }

                HStack(spacing: 8) {
                    Text(Date(timeIntervalSince1970: TimeInterval(ver.updatedAt)).formatted(date: .abbreviated, time: .shortened))
                    Text("·")
                    Text(ByteCountFormatter.string(fromByteCount: ver.size, countStyle: .file))
                    if let sha = ver.sha256, !sha.isEmpty {
                        Text("·")
                        Text(String(sha.prefix(7)))
                            .font(.system(size: 10.5, design: .monospaced))
                    }
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            if isBusy {
                ProgressView()
                    .controlSize(.small)
                    .padding(.trailing, 8)
            } else {
                HStack(spacing: 6) {
                    Button {
                        busyVersionID = ver.id
                        statusNote = "Скачивание версии v\(ver.versionNumber) для просмотра…"
                        Task {
                            await model.previewFileVersion(ver)
                            busyVersionID = nil
                            statusNote = nil
                        }
                    } label: {
                        Image(systemName: "eye")
                    }
                    .buttonStyle(.bordered)
                    .help("Просмотреть версию v\(ver.versionNumber) без изменения текущего файла")

                    Button {
                        exportCopy(of: ver)
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                    }
                    .buttonStyle(.bordered)
                    .help("Сохранить копию версии v\(ver.versionNumber) на Mac…")

                    if !ver.isCurrentVersion {
                        Button("Восстановить") {
                            busyVersionID = ver.id
                            statusNote = "Восстановление версии v\(ver.versionNumber)…"
                            Task {
                                _ = await model.restoreFileVersion(ver)
                                reloadVersions()
                                busyVersionID = nil
                                statusNote = "Версия v\(ver.versionNumber) сделана текущей."
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(ver.isCurrentVersion ? Color.accentColor.opacity(0.28) : Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func reloadVersions() {
        versions = (try? model.database.getFileVersions(fileID: initialFile.id)) ?? [initialFile]
    }

    private func exportCopy(of ver: FileRecord) {
        let panel = NSSavePanel()
        let ns = ver.name as NSString
        let stem = ns.deletingPathExtension
        let ext = ns.pathExtension
        panel.nameFieldStringValue = ext.isEmpty ? "\(stem)-v\(ver.versionNumber)" : "\(stem)-v\(ver.versionNumber).\(ext)"
        if panel.runModal() == .OK, let dest = panel.url {
            busyVersionID = ver.id
            statusNote = "Сохранение копии v\(ver.versionNumber)…"
            Task {
                await model.exportFileVersion(ver, to: dest)
                busyVersionID = nil
                statusNote = "Копия v\(ver.versionNumber) сохранена."
            }
        }
    }
}

/// Compact sheet opened from a Mirror card to browse all files in that mirror and open their version timelines.
struct MirrorVersionsBrowserSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let rule: MirrorRuleRecord

    @State private var entries: [DatabaseManager.SubtreeFileEntry] = []
    @State private var searchText: String = ""
    @State private var onlyMultiVersion: Bool = true
    @State private var selectedFile: FileRecord? = nil

    private var mirrorName: String {
        URL(fileURLWithPath: rule.localPath).lastPathComponent
    }

    private var multiVersionCount: Int {
        entries.filter { $0.versionCount > 1 }.count
    }

    private var filteredEntries: [DatabaseManager.SubtreeFileEntry] {
        entries.filter { entry in
            if onlyMultiVersion && entry.versionCount <= 1 { return false }
            let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if q.isEmpty { return true }
            return entry.relPath.lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("История версий · \(mirrorName)")
                        .font(.system(size: 14, weight: .semibold))
                    Text("Выберите файл, чтобы посмотреть или откатить прошлые версии.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Готово") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            HStack(spacing: 10) {
                TextField("Поиск файла в зеркале…", text: $searchText)
                    .textFieldStyle(.roundedBorder)

                Picker("", selection: $onlyMultiVersion) {
                    Text("С историей (\(multiVersionCount))").tag(true)
                    Text("Все файлы (\(entries.count))").tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 240)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            if filteredEntries.isEmpty {
                ContentUnavailableView(
                    onlyMultiVersion ? "Пока нет файлов с историей" : "Файлы не найдены",
                    systemImage: "clock.arrow.circlepath",
                    description: Text(
                        onlyMultiVersion
                            ? "Когда файл в зеркале изменится, предыдущая версия автоматически сохранится здесь."
                            : "Попробуйте изменить поисковый запрос."
                    )
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(filteredEntries) { entry in
                            HStack(spacing: 10) {
                                Image(nsImage: NSWorkspace.shared.icon(for: entry.file.resolvedUTType))
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                                    .frame(width: 26, height: 26)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.file.name)
                                        .font(.system(size: 12.5, weight: .medium))
                                        .lineLimit(1)
                                    Text(entry.relPath)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }

                                Spacer(minLength: 8)

                                Text("\(entry.versionCount) верс.")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(entry.versionCount > 1 ? Color.accentColor : Color.secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(
                                        (entry.versionCount > 1 ? Color.accentColor : Color.primary).opacity(0.09),
                                        in: Capsule()
                                    )

                                Button("Версии…") {
                                    selectedFile = entry.file
                                }
                                .buttonStyle(.bordered)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                    .padding(14)
                }
            }
        }
        .frame(width: 600, height: 460)
        .onAppear {
            entries = (try? model.database.listSubtreeFiles(inFolderID: rule.remoteFolderID)) ?? []
            if multiVersionCount == 0 {
                onlyMultiVersion = false
            }
        }
        .sheet(item: $selectedFile) { file in
            FileVersionHistoryView(initialFile: file)
                .environment(model)
        }
    }
}


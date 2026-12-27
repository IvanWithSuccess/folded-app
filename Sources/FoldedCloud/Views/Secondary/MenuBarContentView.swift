import AppKit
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
                        Text("Требуется вход в Telegram")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                statusDot
            }
            .padding(.horizontal, 6)

            Divider()

            // Live status / Active transfers
            if !model.isAuthenticated {
                Text("Подключите аккаунт Telegram, чтобы диск Folded Cloud появился в Finder.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
            } else if model.storageHubHealth.hasSecurityWarning || model.storageHubHealth.isInaccessible {
                VStack(alignment: .leading, spacing: 8) {
                    Label(
                        model.storageHubHealth.isInaccessible
                            ? "Канал хранилища удалён"
                            : "Угроза утечки в канале!",
                        systemImage: "exclamationmark.shield.fill"
                    )
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.red)

                    Text(
                        model.storageHubHealth.isInaccessible
                            ? "Канал хранилища больше недоступен в Telegram. Выйдите из аккаунта в Настройках и выберите новое хранилище при входе."
                            : "В канале хранилища обнаружены посторонние участники или публичная ссылка. Проверьте Настройки."
                    )
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                    Button("Открыть настройки…") {
                        model.selectedSettingsTab = .general
                        openMainWindow()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.horizontal, 6)
            } else if model.fileProviderStatus != .enabled {
                VStack(alignment: .leading, spacing: 8) {
                    Label(
                        model.fileProviderStatus == .needsUserApproval
                            ? "Диск не включён в Finder"
                            : "Диск Finder отключён",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.orange)
                    Text(
                        model.fileProviderStatus == .needsUserApproval
                            ? "Включите расширение «Folded Cloud» в Системных настройках macOS."
                            : "Нажмите ниже, чтобы снова добавить диск в боковую панель Finder."
                    )
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    Button(model.fileProviderStatus == .needsUserApproval ? "Открыть Системные настройки" : "Подключить диск в Finder") {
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
                }
                .padding(.horizontal, 6)
            } else if !model.activeTransfers.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Активные передачи (\(model.activeTransfers.count))")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Отменить все") {
                            Task { await model.transferEngine.cancelAllActive() }
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 11))
                    }

                    ForEach(model.activeTransfers.prefix(4)) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Image(systemName: item.direction == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(Color.accentColor)
                                Text(item.fileName)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .lineLimit(1)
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
                .padding(.horizontal, 6)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        if model.isSyncingManifest {
                            ProgressView()
                                .controlSize(.mini)
                            Text("Синхронизация с Telegram…")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                        } else {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .font(.system(size: 13))
                            Text("Все файлы синхронизированы")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.primary)
                        }
                    }

                    let cloudSize = ByteCountFormatter.string(fromByteCount: model.storageStats.totalCloudBytes, countStyle: .file)
                    let cacheSize = ByteCountFormatter.string(fromByteCount: model.storageStats.cachedBytes, countStyle: .file)
                    Text("\(model.storageStats.totalFiles) файлов · \(cloudSize) · кэш \(cacheSize)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 20)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
            }

            // Update banner in Menu Bar whenever a new GitHub Release is available
            if let update = model.updateState.availableUpdate {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Доступна версия \(update.version.description)")
                            .font(.system(size: 12, weight: .semibold))
                        Text("Нажмите, чтобы обновиться")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Обновить") {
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
                            ? "Включить диск в Finder…"
                            : "Открыть Folded Cloud в Finder"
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

                    MenuBarActionRow(icon: "arrow.triangle.2.circlepath", title: "Синхронизировать сейчас") {
                        Task { await model.syncNow() }
                    }

                    MenuBarActionRow(icon: "folder.badge.gearshape", title: "Зеркала папок…") {
                        model.selectedSettingsTab = .mirrors
                        openMainWindow()
                    }

                    MenuBarActionRow(icon: "gearshape", title: "Настройки…") {
                        model.selectedSettingsTab = .general
                        openMainWindow()
                    }

                    MenuBarActionRow(icon: "questionmark.circle", title: "Справка и частые вопросы…") {
                        model.showHelpSheet = true
                        openMainWindow()
                    }
                } else {
                    MenuBarActionRow(icon: "person.badge.key", title: "Войти в аккаунт…") {
                        openMainWindow()
                    }
                }

                Divider()
                    .padding(.vertical, 4)

                MenuBarActionRow(icon: "power", title: "Завершить Folded Cloud", isDestructive: true) {
                    dismiss()
                    NSApp.terminate(nil)
                }
            }
        }
        .padding(10)
        .frame(width: 295)
        .onAppear {
            model.registerMainWindowOpener {
                openWindow(id: "main")
            }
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

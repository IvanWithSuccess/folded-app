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
            ("500 МБ", 0.5),
            ("1 ГБ", 1.0),
            ("1.9 ГБ (стандарт)", 1.9)
        ]
        if maxGB > 1.9 {
            list.append(("3.9 ГБ (Premium)", 3.9))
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

                Spacer(minLength: 8)

                Picker("", selection: $bindable.selectedSettingsTab) {
                    ForEach(SettingsTab.allCases) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 340)

                Spacer(minLength: 8)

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
                    .help("Открыть виртуальный диск Folded Cloud в Finder")

                    Button {
                        model.showHelpSheet = true
                    } label: {
                        Image(systemName: "questionmark.circle")
                    }
                    .buttonStyle(.bordered)
                    .help("Справка и частые вопросы")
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
        .frame(minWidth: 700, idealWidth: 740, minHeight: 500, idealHeight: 540)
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
        .alert("Выйти из аккаунта Telegram?", isPresented: $confirmLogout) {
            Button("Отмена", role: .cancel) {}
            Button("Выйти", role: .destructive) {
                isLoggingOut = true
                Task {
                    await model.logout()
                    isLoggingOut = false
                }
            }
        } message: {
            Text("Локальная сессия, кэш на Mac и диск в Finder будут отключены. Все файлы в Telegram останутся в сохранности.")
        }
        .alert("Сбросить настройки по умолчанию?", isPresented: $confirmResetSettings) {
            Button("Отмена", role: .cancel) {}
            Button("Сбросить", role: .destructive) {
                Task { await model.resetSettingsToDefaults() }
            }
        } message: {
            Text("Потоки загрузки (3), лимит кэша (10 ГБ) и размер части файла вернутся к стандартным значениям. Аккаунт и ключи шифрования не затронутся.")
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
                Text("Импорт ключа шифрования")
                    .font(.headline)
                Text("Введите ключ восстановления формата XXXX-XXXX-… с другого Mac, чтобы расшифровывать ранее загруженные файлы.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                TextField("XXXX-XXXX-XXXX-…", text: $importKeyText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.caption, design: .monospaced))
                HStack {
                    Button("Отмена") {
                        importKeyText = ""
                        showImportKeySheet = false
                    }
                    Spacer()
                    Button("Импортировать") {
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
                    ? "Диск Folded Cloud отключён в настройках macOS"
                    : "Диск Folded Cloud не подключён в Finder")
                    .font(.system(size: 13, weight: .semibold))
                Text(model.fileProviderStatus == .needsUserApproval
                    ? "Откройте Системные настройки → Объекты входа и расширения → File Providers и включите «Folded Cloud»."
                    : "Нажмите «Подключить диск», чтобы добавить Folded Cloud в боковую панель Finder.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            if model.fileProviderStatus == .needsUserApproval {
                Button("Включить…") {
                    Task { await model.openFileProviderSettings() }
                }
                .buttonStyle(.borderedProminent)

                Button("Проверить") {
                    Task { await model.refreshFileProviderStatus() }
                }
                .buttonStyle(.bordered)
            } else {
                Button("Подключить диск") {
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
            .frame(maxWidth: 640)
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
    }

    private var resetDefaultsRow: some View {
        HStack {
            Spacer()
            Button("Сбросить настройки по умолчанию") {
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
                    Text(model.userProfile?.displayName ?? "Не авторизован")
                        .font(.system(size: 14.5, weight: .semibold))
                    if let profile = model.userProfile {
                        Text(profile.isPremium ? "Premium · 3.9 ГБ" : "Стандарт · 1.9 ГБ")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(profile.isPremium ? .purple : .secondary)
                            .padding(.horizontal, 7)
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
                        Text("Выйти")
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
            title: "Виртуальный диск в Finder",
            footer: "Folded Cloud работает как нативный облачный диск прямо в Finder (как iCloud Drive). После закрытия этого окна агент продолжает тихо работать в строке меню."
        ) {
            SettingsRow(
                icon: "folder.fill",
                iconColor: .blue,
                title: "Диск Folded Cloud",
                subtitle: finderStatusSubtitle
            ) {
                HStack(spacing: 8) {
                    if model.fileProviderStatus == .needsUserApproval {
                        Button("Включить…") {
                            Task { await model.openFileProviderSettings() }
                        }
                        .buttonStyle(.borderedProminent)
                    } else if model.fileProviderStatus == .enabled {
                        Button("Переподключить") {
                            Task { await model.reregisterFileProvider() }
                        }
                        .buttonStyle(.bordered)
                        .help("Пересоздать домен Finder при рассинхронизации")

                        Button("Открыть") {
                            Task { await model.revealInFinder() }
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button("Подключить") {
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
                title: "Точка хранения в Telegram",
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
                    .help("Точка хранения выбирается при входе в аккаунт")
            }

            Divider().padding(.leading, 48)

            SettingsRow(
                icon: "arrow.triangle.2.circlepath",
                iconColor: .teal,
                title: "Синхронизация с Telegram",
                subtitle: "\(pluralizedFiles(model.storageStats.totalFiles)) · \(ByteCountFormatter.string(fromByteCount: model.storageStats.totalCloudBytes, countStyle: .file))"
            ) {
                Button {
                    Task { await model.syncNow() }
                } label: {
                    if model.isSyncingManifest {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Синхронизировать")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(model.isSyncingManifest)
            }

            Divider().padding(.leading, 48)

            SettingsRow(
                icon: "power",
                iconColor: model.autostartRequiresApproval ? .orange : .gray,
                title: "Запускать при входе в macOS",
                subtitle: model.autostartRequiresApproval
                    ? "Требуется разрешение в Системных настройках → Объекты входа"
                    : "Работает тихо в строке меню без иконки в Dock"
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
            return "Проверка…"
        case .healthy(_, let isSaved):
            return isSaved ? "Избранное" : "Приватный"
        case .outsidersDetected:
            return "Посторонние"
        case .channelBecamePublic:
            return "Публичный"
        case .channelDeletedOrInaccessible:
            return "Недоступен"
        }
    }

    private var storageHubSubtitle: String {
        switch model.storageHubHealth {
        case .unknown:
            return "Проверка канала…"
        case .healthy(let title, let isSaved):
            return isSaved ? "Избранное (Saved Messages)" : "\(title) · только вы"
        case .outsidersDetected(let title, let count):
            return "\(title) · Внимание: участников \(count)!"
        case .channelBecamePublic(let title, let username):
            return "\(title) · Внимание: публичный (@\(username))!"
        case .channelDeletedOrInaccessible:
            return "Канал удалён или недоступен в Telegram"
        }
    }

    private var storageHubAlertBanner: some View {
        let isDeleted = model.storageHubHealth.isInaccessible
        let accent: Color = .red
        let copy: (title: String, detail: String) = {
            switch model.storageHubHealth {
            case .outsidersDetected(let name, let count):
                let e2eeNote = model.isE2EEEnabled
                    ? "Новые файлы зашифрованы E2EE, но посторонние видят сообщения и незашифрованные файлы."
                    : "Шифрование E2EE выключено — посторонние могут скачать ваши файлы!"
                return (
                    "Угроза утечки данных в канале «\(name)»",
                    "В канале обнаружены посторонние (участников: \(count)). Удалите их в Telegram и сбросьте ссылку-приглашение, либо выйдите и подключите другой канал. \(e2eeNote)"
                )
            case .channelBecamePublic(let name, let username):
                return (
                    "Канал «\(name)» стал публичным (@\(username))",
                    "Любой пользователь Telegram может найти этот канал и получить доступ к сообщениям. Сделайте канал снова закрытым в Telegram или выйдите из аккаунта."
                )
            case .channelDeletedOrInaccessible(let name):
                return (
                    "Канал хранилища\(name.map { " «\($0)»" } ?? "") удалён или недоступен",
                    "Синхронизация с Telegram остановлена. Выйдите из аккаунта и выберите новое хранилище при повторном входе."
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
                Button("Проверить") {
                    Task { await model.refreshStorageHubHealth() }
                }
                .buttonStyle(.bordered)

                Button("Выйти…") {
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
                Text("Доступна новая версия Folded Cloud \(update.version.description)")
                    .font(.system(size: 12.5, weight: .semibold))
                Text("Текущая версия: \(model.config.appVersion). Обновление проверено по SHA-256 с GitHub Releases.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Button("Подробнее…") {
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
                    Text("Обновить")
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
            title: "Обновления приложения",
            footer: "Обновления загружаются напрямую с GitHub Releases с обязательной проверкой контрольной суммы SHA-256 перед установкой."
        ) {
            SettingsRow(
                icon: "arrow.down.app.fill",
                iconColor: .blue,
                title: "Версия \(model.config.appVersion)",
                subtitle: updateStatusSubtitle
            ) {
                HStack(spacing: 8) {
                    if model.updateState.availableUpdate != nil {
                        Button("Обновить…") {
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
                            Text("Проверить")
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
                title: "Автоматически проверять обновления",
                subtitle: "Уведомлять при выходе нового релиза на GitHub"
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
                title: "Автоматически устанавливать обновления",
                subtitle: "Скачивает, проверяет SHA-256 и обновляет, когда нет активных передач"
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
            return "Проверка обновлений с GitHub Releases"
        case .checking:
            return "Проверка новых релизов на GitHub…"
        case .upToDate:
            return "Установлена последняя версия"
        case .available(let u):
            return "Доступна версия \(u.version.description)"
        case .downloading(let u, let progress):
            return "Загрузка \(u.version.description): \(Int(progress * 100))%"
        case .verifying(let u):
            return "Проверка подписи и SHA-256 для \(u.version.description)…"
        case .installing(let u):
            return "Установка \(u.version.description) и перезапуск…"
        case .failed(let msg):
            return msg
        }
    }

    private var finderStatusSubtitle: String {
        switch model.fileProviderStatus {
        case .enabled: return "Активен и синхронизирован с Finder"
        case .needsUserApproval: return "Требуется включить в Системных настройках macOS"
        case .notRegistered: return "Не подключён"
        }
    }

    // MARK: - Storage & Speed

    private var storageSection: some View {
        @Bindable var bindable = model
        let cacheFraction = min(1.0, Double(model.storageStats.cachedBytes) / max(1.0, model.maxCacheGB * 1024 * 1024 * 1024))

        return SettingsGroup(
            title: "Кэш и производительность",
            footer: "Кэш хранит недавно открытые в Finder файлы на SSD для мгновенного доступа. Очистка кэша не удаляет файлы из Telegram."
        ) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Локальный кэш на SSD")
                        .font(.system(size: 13, weight: .medium))
                    Spacer()
                    Text("\(ByteCountFormatter.string(fromByteCount: model.storageStats.cachedBytes, countStyle: .file)) из \(Int(model.maxCacheGB)) ГБ")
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
                title: "Лимит кэша на SSD",
                subtitle: "Автоматическая очистка старых копий (LRU)"
            ) {
                HStack(spacing: 10) {
                    Stepper("\(Int(model.maxCacheGB)) ГБ", value: $bindable.maxCacheGB, in: 1...100, step: 1)
                        .onChange(of: model.maxCacheGB) { _, _ in
                            Task { await model.savePerformanceSettings() }
                        }
                    Button("Очистить") {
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
                title: "Потоки загрузки",
                subtitle: "Одновременных частей при передаче"
            ) {
                Stepper("\(model.maxConcurrentChunks)", value: $bindable.maxConcurrentChunks, in: 1...8)
                    .onChange(of: model.maxConcurrentChunks) { _, _ in
                        Task { await model.savePerformanceSettings() }
                    }
            }

            Divider().padding(.leading, 48)

            SettingsRow(
                icon: "square.split.2x2.fill",
                iconColor: .teal,
                title: "Размер части файла",
                subtitle: "Для файлов больше лимита Telegram"
            ) {
                Picker("", selection: $bindable.customChunkLimitGB) {
                    ForEach(chunkPresets, id: \.gb) { preset in
                        Text(preset.label).tag(preset.gb)
                    }
                }
                .labelsHidden()
                .frame(width: 170)
                .onChange(of: model.customChunkLimitGB) { _, _ in
                    Task { await model.savePerformanceSettings() }
                }
            }
        }
    }

    // MARK: - Encryption (E2EE)

    private var encryptionSection: some View {
        SettingsGroup(
            title: "Сквозное шифрование (E2EE)",
            footer: "Новые файлы шифруются на MacBook ключом AES-256-GCM до отправки в Telegram. Ключ безопасно хранится в Связке ключей macOS."
        ) {
            SettingsRow(
                icon: "lock.fill",
                iconColor: .green,
                title: "Шифрование AES-256-GCM",
                subtitle: model.isE2EEEnabled ? "Включено для новых загрузок" : "Отключено"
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
                title: "Ключ восстановления",
                subtitle: "Для расшифровки файлов на другом MacBook"
            ) {
                HStack(spacing: 8) {
                    if model.keychain.hasMasterKey() {
                        Button("Показать (Touch ID)") {
                            Task {
                                let key = await model.revealRecoveryKeyWithTouchID()
                                withAnimation(.snappy(duration: 0.25)) {
                                    revealedKey = key
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                    } else {
                        Button("Создать ключ") {
                            try? model.setupE2EEKey()
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    Button("Импорт…") {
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
                    Button("Копировать") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(revealedKey, forType: .string)
                        model.showBanner("Ключ скопирован в буфер обмена")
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

    private func pluralizedFiles(_ count: Int) -> String {
        let mod100 = count % 100
        let mod10 = count % 10
        if mod100 >= 11 && mod100 <= 14 { return "\(count) файлов" }
        switch mod10 {
        case 1: return "\(count) файл"
        case 2, 3, 4: return "\(count) файла"
        default: return "\(count) файлов"
        }
    }
}

struct RecoveryKeySheet: View {
    let recoveryKey: String
    let onClose: () -> Void
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Ключ восстановления шифрования", systemImage: "key.fill")
                .font(.title3.bold())
            Text("Сохраните этот ключ в надёжном месте. Он потребуется для расшифровки ваших файлов, если вы войдёте на другом Mac.")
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
                Button(copied ? "Скопировано" : "Скопировать ключ") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(recoveryKey, forType: .string)
                    withAnimation { copied = true }
                }
                .buttonStyle(.bordered)
                Spacer()
                Button("Готово") { onClose() }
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
                Text("Что нового")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                ScrollView {
                    Text(update.releaseNotes)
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
                        Text("Загрузка обновления…")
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
                    Text("Проверка контрольной суммы SHA-256…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if case .installing = model.updateState {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Установка и перезапуск Folded Cloud…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                Button("Пропустить версию") {
                    model.skipAvailableUpdate()
                }
                .buttonStyle(.bordered)
                .disabled(model.updateState.isBusy)

                Button("GitHub") {
                    NSWorkspace.shared.open(update.releasePageURL)
                }
                .buttonStyle(.bordered)

                Spacer()

                Button("Позже") {
                    dismiss()
                }
                .buttonStyle(.bordered)
                .disabled(model.updateState.isBusy)

                Button(update.canAutoInstall ? "Обновить и перезапустить" : "Скачать на GitHub") {
                    Task { await model.installAvailableUpdate() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.updateState.isBusy)
            }
        }
        .padding(22)
        .frame(width: 490)
    }
}

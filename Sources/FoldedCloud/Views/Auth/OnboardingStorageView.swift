import SwiftUI

/// Clean, unobtrusive 3-step Apple Setup Assistant on first launch:
/// Step 1: Choose Telegram Storage Hub & optional E2EE
/// Step 2: Enable virtual disk in macOS Finder (live check, skippable)
/// Step 3: Quick 3-point guide + Open in Finder
struct OnboardingStorageView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme

    enum Step: Int, CaseIterable {
        case storage = 0
        case finder = 1
        case guide = 2

        var title: String {
            switch self {
            case .storage: return "Настройка хранилища"
            case .finder: return "Подключение диска в Finder"
            case .guide: return "Всё готово к работе"
            }
        }
    }

    enum HubChoice: String, CaseIterable {
        case createChannel = "Новый приватный канал (рекомендуемо)"
        case savedMessages = "Избранное (Saved Messages)"
        case existingChannel = "Существующий канал"
    }

    @State private var step: Step = .storage
    @State private var hubChoice: HubChoice = .createChannel
    @State private var newChannelTitle: String = "Folded Cloud Storage"
    @State private var selectedChannelID: Int64?
    @State private var enableE2EE: Bool = true
    @State private var useCustomPassphrase: Bool = false
    @State private var passphrase: String = ""
    @State private var isWorking: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            // Compact Header + Subtle Step Dots
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    ForEach(Step.allCases, id: \.self) { s in
                        Capsule()
                            .fill(s.rawValue <= step.rawValue ? Color.accentColor : Color.primary.opacity(0.12))
                            .frame(width: s == step ? 24 : 8, height: 6)
                            .animation(.snappy(duration: 0.25), value: step)
                    }
                }
                .padding(.top, 18)

                Image("BrandLogo")
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    )

                Text(step.title)
                    .font(.system(size: 20, weight: .semibold))

                if step == .storage, let profile = model.userProfile {
                    HStack(spacing: 6) {
                        Text("Аккаунт: \(profile.displayName)")
                        if profile.isPremium {
                            Text("Premium · 3.9 ГБ")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 1.5)
                                .background(Color.purple.opacity(0.15), in: Capsule())
                                .foregroundStyle(.purple)
                        }
                    }
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.bottom, 16)

            // Step Content (Directional Apple Setup Assistant Slide + Fade)
            ZStack {
                switch step {
                case .storage:
                    storageStepContent
                        .transition(.asymmetric(
                            insertion: .move(edge: .trailing).combined(with: .opacity),
                            removal: .move(edge: .leading).combined(with: .opacity)
                        ))
                case .finder:
                    finderStepContent
                        .transition(.asymmetric(
                            insertion: .move(edge: .trailing).combined(with: .opacity),
                            removal: .move(edge: .leading).combined(with: .opacity)
                        ))
                case .guide:
                    guideStepContent
                        .transition(.asymmetric(
                            insertion: .move(edge: .trailing).combined(with: .opacity),
                            removal: .move(edge: .leading).combined(with: .opacity)
                        ))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            Divider()

            // Unified Native Footer Bar
            footerBar
                .padding(.horizontal, 24)
                .padding(.vertical, 14)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .animation(.spring(response: 0.36, dampingFraction: 0.86), value: step)
    }

    // MARK: - Step 1: Storage Hub & E2EE

    private var duplicateChannelTitleMatch: TelegramChannelInfo? {
        let trimmed = newChannelTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        return model.availableChannels.first { $0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == trimmed }
    }

    private var storageStepContent: some View {
        Form {
            Section("Точка хранения в Telegram") {
                Picker("Где хранить файлы", selection: $hubChoice) {
                    ForEach(HubChoice.allCases, id: \.self) { choice in
                        Text(choice.rawValue).tag(choice)
                    }
                }
                .pickerStyle(.radioGroup)

                if hubChoice == .createChannel {
                    TextField("Название канала", text: $newChannelTitle)
                    Text("Создаётся закрытый приватный канал без публичной ссылки и без других участников — доступ будет только у вас.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let existing = duplicateChannelTitleMatch {
                        Label("У вас уже есть закрытый канал «\(existing.title)». Его можно подключить в пункте «Существующий канал», либо создать отдельный новый.", systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                } else if hubChoice == .existingChannel {
                    HStack {
                        if model.isLoadingChannels {
                            ProgressView().controlSize(.small)
                            Text("Поиск ваших закрытых каналов…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                        } else if model.availableChannels.isEmpty {
                            Text("Подходящих закрытых каналов (где вы создатель и единственный участник) не найдено.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                        } else {
                            Picker("Канал", selection: $selectedChannelID) {
                                ForEach(model.availableChannels) { ch in
                                    Text(ch.title).tag(Optional(ch.id))
                                }
                            }
                        }

                        Button {
                            Task {
                                await model.refreshAvailableChannels()
                                if selectedChannelID == nil || !model.availableChannels.contains(where: { $0.id == selectedChannelID }) {
                                    selectedChannelID = model.availableChannels.first?.id
                                }
                            }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .help("Обновить список закрытых каналов")
                        .disabled(model.isLoadingChannels)
                    }
                    Text("Для безопасности доступны только ваши приватные каналы без публичной ссылки и без посторонних подписчиков (1 участник). Все файлы и манифест в канале подгрузятся автоматически.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Шифрование (E2EE)") {
                Toggle("Включить сквозное шифрование AES-256-GCM", isOn: $enableE2EE)
                if enableE2EE {
                    Text("Файлы шифруются на MacBook до отправки в Telegram и автоматически расшифровываются при открытии в Finder.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Toggle("Задать собственный мастер-пароль (иначе ключ в Keychain)", isOn: $useCustomPassphrase)
                    if useCustomPassphrase {
                        SecureField("Мастер-пароль (мин. 8 символов)", text: $passphrase)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .padding(.horizontal, 12)
        .onAppear {
            if selectedChannelID == nil {
                selectedChannelID = model.availableChannels.first?.id
            }
        }
        .onChange(of: hubChoice) { _, newChoice in
            if newChoice == .existingChannel && selectedChannelID == nil {
                selectedChannelID = model.availableChannels.first?.id
            }
        }
    }

    // MARK: - Step 2: Enable Virtual Disk in Finder

    private var finderStepContent: some View {
        VStack(spacing: 18) {
            Spacer()

            ZStack {
                Circle()
                    .fill((model.fileProviderStatus == .enabled ? Color.green : Color.accentColor).opacity(0.14))
                    .frame(width: 68, height: 68)
                Image(systemName: model.fileProviderStatus == .enabled ? "checkmark.circle.fill" : "folder.badge.plus")
                    .font(.system(size: 32))
                    .foregroundStyle(model.fileProviderStatus == .enabled ? .green : Color.accentColor)
                    .contentTransition(.symbolEffect(.replace))
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.78), value: model.fileProviderStatus)

            if model.fileProviderStatus == .enabled {
                VStack(spacing: 6) {
                    Text("Диск Folded Cloud подключён в Finder")
                        .font(.system(size: 16, weight: .semibold))
                    Text("Он уже появился в боковой панели Finder в разделе «Места», рядом с iCloud Drive.")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 400)
                }
            } else {
                VStack(spacing: 10) {
                    Text("Включите расширение в Системных настройках")
                        .font(.system(size: 15.5, weight: .semibold))

                    VStack(alignment: .leading, spacing: 6) {
                        guideBullet("1", "Нажмите кнопку ниже — откроются Системные настройки macOS.")
                        guideBullet("2", "Откройте раздел File Providers (или «Расширения»).")
                        guideBullet("3", "Включите переключатель рядом с Folded Cloud.")
                    }
                    .padding(14)
                    .frame(maxWidth: 430, alignment: .leading)
                    .background(cardBackground)

                    HStack(spacing: 10) {
                        Button("Открыть Системные настройки") {
                            Task { await model.openFileProviderSettings() }
                        }
                        .buttonStyle(.borderedProminent)

                        Button("Проверить") {
                            Task { await model.refreshFileProviderStatus() }
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.top, 4)
                }
            }

            Spacer()
        }
        .padding(.horizontal, 28)
        .onAppear {
            Task { await model.refreshFileProviderStatus() }
        }
    }

    // MARK: - Step 3: Brief Unobtrusive Guide

    private var guideStepContent: some View {
        VStack(spacing: 12) {
            Spacer(minLength: 8)

            VStack(spacing: 12) {
                featureRow(
                    icon: "folder.fill",
                    color: .blue,
                    title: "Работайте с файлами прямо в Finder",
                    subtitle: "Перетаскивайте файлы, создавайте папки и просматривайте фото по пробелу. Файлы загружаются с Telegram по требованию."
                )
                Divider().padding(.leading, 44)
                featureRow(
                    icon: "menubar.rectangle",
                    color: .indigo,
                    title: "Тихая работа в строке меню",
                    subtitle: "Закройте это окно — Folded Cloud останется в верхней строке меню, без иконки в Dock. Там видны активные передачи и настройки."
                )
                Divider().padding(.leading, 44)
                featureRow(
                    icon: "folder.badge.gearshape",
                    color: .teal,
                    title: "Авто-зеркала папок (по желанию)",
                    subtitle: "В Настройках → Зеркала можно выбрать любую папку на Mac для автоматического резервного копирования."
                )
            }
            .padding(16)
            .frame(maxWidth: 460)
            .background(cardBackground)

            Spacer(minLength: 8)
        }
        .padding(.horizontal, 24)
    }

    // MARK: - Footer Bar

    @ViewBuilder
    private var footerBar: some View {
        HStack {
            switch step {
            case .storage:
                Spacer()
                Button {
                    isWorking = true
                    Task {
                        let ok = await model.completeOnboardingStorageStep(
                            useSavedMessages: hubChoice == .savedMessages,
                            channelID: hubChoice == .existingChannel ? selectedChannelID : nil,
                            createNewChannelTitle: hubChoice == .createChannel ? newChannelTitle : nil,
                            enableE2EE: enableE2EE,
                            passphrase: (enableE2EE && useCustomPassphrase) ? passphrase : nil
                        )
                        isWorking = false
                        if ok {
                            step = .finder
                        }
                    }
                } label: {
                    if isWorking {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Продолжить")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    isWorking
                        || (hubChoice == .existingChannel && selectedChannelID == nil)
                        || (enableE2EE && useCustomPassphrase && passphrase.count < 8)
                )

            case .finder:
                if model.fileProviderStatus != .enabled {
                    Button("Настроить позже") {
                        step = .guide
                    }
                    .buttonStyle(.bordered)
                }
                Spacer()
                Button("Далее") {
                    step = .guide
                }
                .buttonStyle(.borderedProminent)

            case .guide:
                Button("Готово") {
                    Task { await model.finishOnboarding(openFinder: false) }
                }
                .buttonStyle(.bordered)

                Spacer()

                Button {
                    Task { await model.finishOnboarding(openFinder: true) }
                } label: {
                    Label("Открыть диск в Finder", systemImage: "folder")
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private func guideBullet(_ num: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(num)
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
                .background(Circle().fill(Color.primary.opacity(0.07)))
            Text(text)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func featureRow(icon: String, color: Color, title: String, subtitle: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(color.gradient)
                    .frame(width: 30, height: 30)
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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

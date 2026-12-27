import SwiftUI

/// Unobtrusive native macOS Help & FAQ sheet accessible from the `?` button in Settings or Menu Bar.
struct HelpGuideView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    let onClose: () -> Void

    @State private var expandedFAQ: Set<Int> = [0]

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 10) {
                Image("BrandLogo")
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 24, height: 24)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                Text("Справка и частые вопросы")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Button("Готово") { onClose() }
                    .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // Quick Start 4-Step Card
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Быстрый старт")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.leading, 8)

                        VStack(spacing: 12) {
                            quickStepRow(
                                number: "1",
                                title: "Откройте Folded Cloud в Finder",
                                detail: "Диск расположен в боковой панели Finder в разделе «Места» рядом с iCloud Drive."
                            )
                            Divider().padding(.leading, 32)
                            quickStepRow(
                                number: "2",
                                title: "Работайте с файлами как на обычном диске",
                                detail: "Файлы автоматически делятся на части, при включённом E2EE шифруются AES-256-GCM и сохраняются в ваш Telegram."
                            )
                            Divider().padding(.leading, 32)
                            quickStepRow(
                                number: "3",
                                title: "Настройте двусторонние зеркала для нескольких Mac",
                                detail: "В Настройках → Зеркала можно связать локальную папку с облаком («С Mac в облако») или выгрузить облачную папку на другой Mac («Из облака на Mac»)."
                            )
                            Divider().padding(.leading, 32)
                            quickStepRow(
                                number: "4",
                                title: "Контролируйте агент из строки меню",
                                detail: "После закрытия окна настроек Folded Cloud тихо работает в верхнем меню-баре без иконки в Dock. Включите автозапуск в Настройках, чтобы диск всегда был готов."
                            )
                        }
                        .padding(14)
                        .background(cardBackground)
                    }

                    // FAQ Accordion
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Частые вопросы")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.leading, 8)

                        VStack(spacing: 0) {
                            faqItem(
                                index: 0,
                                question: "Диск Folded Cloud не отображается в Finder — как включить?"
                            ) {
                                VStack(alignment: .leading, spacing: 10) {
                                    Text("macOS требует один раз разрешить расширение File Provider. Откройте Системные настройки → Основные → Объекты входа и расширения → File Providers и включите «Folded Cloud». Если диск пропал после обновления, нажмите «Переподключить диск».")
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)

                                    HStack(spacing: 8) {
                                        Button("Открыть Системные настройки") {
                                            Task { await model.openFileProviderSettings() }
                                        }
                                        .buttonStyle(.borderedProminent)

                                        Button("Переподключить диск") {
                                            Task { await model.reregisterFileProvider() }
                                        }
                                        .buttonStyle(.bordered)
                                    }
                                }
                            }

                            Divider().padding(.leading, 14)

                            faqItem(
                                index: 1,
                                question: "Как работают двусторонние зеркала (Mac ↔ Облако) на нескольких Mac?"
                            ) {
                                Text("Вы можете подключить зеркало в двух направлениях: «С Mac в облако» (создать новую папку или привязаться к существующей) и «Из облака на Mac» (выгрузить уже существующую папку из Folded Cloud на другой компьютер). В режиме «Mac ↔ Облако» изменения подтягиваются в обе стороны с проверкой по SHA-256. Удаление файлов на одном Mac не стирает их в облаке — зеркало только добавляет и обновляет файлы. Если один файл одновременно изменили на двух Mac, локальная копия сохраняется рядом с пометкой «(конфликт …)», чтобы ни один байт не пропал.")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Divider().padding(.leading, 14)

                            faqItem(
                                index: 2,
                                question: "Что будет, если удалить папку зеркала в Корзину Finder?"
                            ) {
                                Text("Если вы переместите облачную папку зеркала в Корзину в Finder, Folded Cloud сразу поставит это зеркало на паузу со статусом «Папка в корзине», чтобы новые правки не загружались в корзину. В Настройках → Зеркала вы сможете в один клик восстановить папку из корзины или удалить правило зеркала (локальные файлы на MacBook останутся нетронутыми). После очистки Корзины Finder правило зеркала удаляется автоматически.")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Divider().padding(.leading, 14)

                            faqItem(
                                index: 3,
                                question: "Как посмотреть и восстановить прошлые версии файлов?"
                            ) {
                                Text("Откройте Настройки → Зеркала и нажмите «История версий» на карточке нужного зеркала (при включённой опции «Сохранять историю версий»). Выберите любой файл, чтобы открыть любую прошлую версию для просмотра, сохранить её отдельной копией на Mac или восстановить — тогда она сразу обновится в Finder и в локальной папке двустороннего зеркала.")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Divider().padding(.leading, 14)

                            faqItem(
                                index: 4,
                                question: "Почему в Finder появилась надпись «Синхронизацию можно выполнять, только если запущен Folded Cloud»?"
                            ) {
                                Text("Так работает нативный Apple File Provider (как у Google Диска): когда приложение Folded Cloud закрыто, синхронизация приостанавливается, а уже скачанные локально файлы остаются доступными. Запустите Folded Cloud — и баннер сразу исчезнет. Чтобы диск работал всегда, включите «Запускать при входе в систему» в Настройках → Основные.")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Divider().padding(.leading, 14)

                            faqItem(
                                index: 5,
                                question: "Занимают ли облачные файлы место на SSD MacBook?"
                            ) {
                                Text("Нет. Файлы в диске Folded Cloud хранятся в Telegram и скачиваются на Mac только в момент открытия. Чтобы освободить место вручную, нажмите правой кнопкой по файлу в Finder → «Удалить загрузку» — файл останется в облаке. Кэш также автоматически очищается по лимиту в Настройках → Хранилище. Локальные папки зеркал, напротив, всегда хранятся на диске Mac для офлайн-работы.")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Divider().padding(.leading, 14)

                            faqItem(
                                index: 6,
                                question: "Перенесутся ли файлы из старой версии Folded (v1)?"
                            ) {
                                Text("Да. При первом входе Folded Cloud автоматически находит манифест первой версии (#folded_manifest / manifest.json), безопасно конвертирует все папки и ссылки на файлы в актуальный формат v2 и подключает ранее загруженные файлы без повторной загрузки и без удаления старого манифеста.")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Divider().padding(.leading, 14)

                            faqItem(
                                index: 7,
                                question: "Какой максимальный размер файла и зачем нужен ключ восстановления E2EE?"
                            ) {
                                Text("Ограничений на размер файла нет: файлы больше лимита Telegram (1.9 ГБ стандарт / 3.9 ГБ Premium) автоматически делятся на части и собираются обратно при открытии. При включённом шифровании AES-256-GCM файлы шифруются на Mac до отправки. Сохраните ключ восстановления (Настройки → Шифрование → Показать), чтобы открывать зашифрованные файлы на другом MacBook.")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .background(cardBackground)
                    }
                }
                .padding(20)
            }
        }
        .frame(width: 590, height: 580)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func quickStepRow(number: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(number)
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Circle().fill(Color.accentColor))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func faqItem<Content: View>(
        index: Int,
        question: String,
        @ViewBuilder answer: @escaping () -> Content
    ) -> some View {
        let isExpanded = expandedFAQ.contains(index)

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    if isExpanded {
                        expandedFAQ.remove(index)
                    } else {
                        expandedFAQ.insert(index)
                    }
                }
            } label: {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 14)

                    Text(question)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                answer()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 38)
                    .padding(.trailing, 16)
                    .padding(.bottom, 12)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .clipped()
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

# Руководство по сборке и публикации релизов (GitHub Actions)

Folded Cloud использует **Semantic Versioning** (`vMAJOR.MINOR.PATCH`, например `v2.0.0`, `v2.1.0`, `v2.2.0-beta.1`) и автоматический конвейер **GitHub Actions**.

---

## 1. Настройка секретов в GitHub (один раз)

Откройте в репозитории **Settings → Secrets and variables → Actions → New repository secret** и добавьте:

### Обязательные секреты (для рабочей Telegram-авторизации)
| Секрет | Описание |
|---|---|
| `TELEGRAM_API_ID` | Числовой `api_id` с [my.telegram.org](https://my.telegram.org) |
| `TELEGRAM_API_HASH` | Строковый `api_hash` с [my.telegram.org](https://my.telegram.org) |

### Опциональные секреты (для подписи Apple Developer ID и нотаризации Gatekeeper)
Если эти секреты не заданы, workflow автоматически соберёт **ad-hoc подписанный** релиз (`.dmg` + `.zip` + `SHA256SUMS.txt`), который тоже работает и обновляется. Когда вы подключите сертификат **Developer ID Application**, добавьте:

| Секрет | Описание |
|---|---|
| `DEVELOPMENT_TEAM` | 10-символьный Apple Team ID (например, `N5GFNZKVKT`) |
| `APP_GROUP_ID` | Идентификатор App Group (например, `N5GFNZKVKT.com.folded.cloud`) |
| `DEVELOPER_ID_IDENTITY` | Полное имя сертификата (`Developer ID Application: Your Name (TEAMID)`) |
| `MACOS_CERT_P12` | Сертификат `.p12`, закодированный в base64 (`base64 -i cert.p12 \| pbcopy`) |
| `MACOS_CERT_PASSWORD` | Пароль от `.p12` |
| `APPLE_ID` | Apple ID для `xcrun notarytool` |
| `APPLE_APP_SPECIFIC_PASSWORD` | App-Specific Password с [appleid.apple.com](https://appleid.apple.com) |

---

## 2. Как выпустить новый релиз

### Вариант А — через скрипт (рекомендуется)

```bash
# 1. Обновите CHANGELOG.md и подготовьте версию:
./scripts/release.sh 2.0.0

# 2. Закоммитьте, поставьте тег и отправьте на GitHub:
git add project.yml FoldedCloud.xcodeproj CHANGELOG.md
git commit -m "chore(release): v2.0.0"
git tag -a "v2.0.0" -m "Folded Cloud v2.0.0"
git push origin HEAD && git push origin v2.0.0
```

### Вариант Б — вручную через интерфейс GitHub
Откройте **Actions → Release · macOS DMG & Auto-Update → Run workflow**, укажите версию (например `2.0.0`) и нажмите **Run workflow**.

---

## 3. Что произойдёт автоматически

1. Запустятся все **тесты `FoldedCoreTests`** и проверка **58 теорем Lean 4** (при любой ошибке релиз остановится).
2. В `project.yml` автоматически проставятся `MARKETING_VERSION` и `CURRENT_PROJECT_VERSION`.
3. Соберётся Release-сборка `Folded Cloud.app` (`arm64`, со встроенными `FoldedFileProvider.appex` и `FoldedQuickLook.appex`).
4. Скрипт `scripts/package-release.sh` создаст три артефакта:
   - `FoldedCloud-<версия>-macos-arm64.dmg` — образ установщика для пользователей;
   - `FoldedCloud-<версия>-macos-arm64.zip` — архив для встроенного автообновления;
   - `SHA256SUMS.txt` — контрольные суммы SHA-256 (проверяются автообновлятором до распаковки).
5. Опубликуется красивый **GitHub Release** с автосгенерированным списком изменений.
6. У всех установленных копий **Folded Cloud** при следующей проверке (или при запуске) появится нативное уведомление macOS и кнопка **«Обновить»** (либо автообновление выполнится само, если оно включено в настройках).


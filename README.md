<div align="center">
  <img src="docs/assets/logo.png" alt="Folded Cloud Logo" width="112" height="112" />
  <h1>Folded Cloud</h1>
  <p><strong>Нативный виртуальный облачный диск в Finder для macOS на базе Telegram</strong></p>
  <p>Swift 6 · Apple File Provider · TDLib · AES-256-GCM E2EE · Двусторонние зеркала · Формальная верификация Lean 4</p>

  <p>
    <a href="https://ivanwithsuccess.github.io/folded-app/">
      <img src="https://img.shields.io/badge/Website%20%26%20Guide-GitHub%20Pages-0A84FF?style=for-the-badge&logo=safari&logoColor=white" alt="Website & Guide" />
    </a>
    <a href="https://github.com/IvanWithSuccess/folded-app/releases/latest">
      <img src="https://img.shields.io/github/v/release/IvanWithSuccess/folded-app?style=for-the-badge&logo=apple&label=Download%20macOS&color=0A84FF" alt="Latest Release" />
    </a>
    <a href="https://github.com/IvanWithSuccess/folded-app/actions/workflows/ci.yml">
      <img src="https://img.shields.io/github/actions/workflow/status/IvanWithSuccess/folded-app/ci.yml?branch=swift-macos&style=for-the-badge&logo=githubactions&label=CI" alt="CI Status" />
    </a>
    <img src="https://img.shields.io/badge/Swift-6.0-F05138?style=for-the-badge&logo=swift&logoColor=white" alt="Swift 6" />
    <img src="https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-111111?style=for-the-badge&logo=apple&logoColor=white" alt="macOS 14+" />
    <img src="https://img.shields.io/badge/Lean%204-58%20Proofs%20Verified-2EA043?style=for-the-badge" alt="Lean 4 Verified" />
    <a href="LICENSE">
      <img src="https://img.shields.io/badge/License-PolyForm%20Shield-orange?style=for-the-badge" alt="License" />
    </a>
  </p>
</div>

---

**Folded Cloud** превращает ваш личный аккаунт Telegram в нативный облачный диск прямо в **Finder** (в разделе «Места», рядом с iCloud Drive и Google Drive). Без лишних окон и отдельных браузеров файлов — всё взаимодействие происходит через стандартный Finder, а лёгкий агент тихо работает в строке меню macOS.

## Возможности

| Модуль | Что делает |
|---|---|
| **Диск в Finder (`Apple File Provider`)** | Файлы и папки отображаются нативно в Finder, скачиваются по требованию, поддерживают Quick Look, миниатюры до скачивания, Корзину и баннер статуса офлайн (как Google Drive). |
| **Сквозное шифрование (E2EE)** | Потоковое поблочное шифрование **AES-256-GCM** (`CryptoKit`) на MacBook до отправки в Telegram. Мастер-ключ хранится в macOS Keychain с защитой Touch ID и экспортом Recovery Key. |
| **Без ограничений на размер файла** | Автоматическая потоковая нарезка (`StreamChunker`, O(1) RAM) с поддержкой стандартных аккаунтов (до 1.9 ГБ/часть) и Telegram Premium (до 3.9 ГБ/часть). |
| **Двусторонние зеркала (`Mac ↔ Облако`)** | Синхронизация выбранных папок Mac с облаком в обе стороны (включая обратные зеркала *«Из облака на Mac»* для работы с нескольких компьютеров), сверка по SHA-256, защита от потери правок (конфликт-копии) и **история версий**. |
| **Безопасность канала хранения** | Поддерживаются только «Избранное» или личные закрытые каналы, где вы создатель и единственный участник (`memberCount == 1`). В реальном времени отслеживается удаление канала, появление публичной ссылки или посторонних подписчиков. |
| **Обратная совместимость v1 → v2** | Автоматический импорт и миграция старых манифестов Folded v1 (`#folded_manifest` / `manifest.json`) в актуальный сжатый формат v2 без повторной загрузки файлов. |
| **Автообновления с GitHub Releases** | Фоновая проверка релизов, нативные уведомления macOS и безопасное автообновление в один клик с обязательной проверкой **SHA-256** по `SHA256SUMS.txt` и откатом при ошибке. |

---

## Архитектура

```mermaid
flowchart LR
    Finder["macOS Finder & Quick Look"] <--> FP["FoldedFileProvider.appex<br/>(Sandboxed Extension)"]
    FP <--> IPC["AppGroupIPC<br/>(SQLite WAL + Darwin Notify + flock)"]
    IPC <--> Host["Folded Cloud.app<br/>(Menu Bar Agent)"]
    Host <--> Mirror["MirrorEngine<br/>(FSEvents + SHA-256 3-way)"]
    Host <--> Crypto["CryptoEngine & StreamChunker<br/>(AES-256-GCM + Keychain)"]
    Host <--> TDLib["TDLib 1.8.71<br/>(MTProto)"]
    TDLib <--> TG["Telegram Cloud<br/>(Private Channel / Saved Messages)"]
    Host -. "SHA-256 Verified" .-> GH["GitHub Releases<br/>(Auto-Updater)"]
```

### Структура проекта

- [`Packages/FoldedCore`](Packages/FoldedCore) — ядро на Swift 6: `GRDB` SQLite WAL + FTS5, `CryptoEngine` (`FLDE` v1), `KeychainVault`, `StreamChunker`, `ManifestCodec` (v1→v2 + защита от zip-бомб), `MirrorReconciler`, `StorageHubPolicy`, `SafePathValidator`, `ReleaseUpdatePolicy`, `AppGroupIPC`.
- [`Sources/FoldedCloud`](Sources/FoldedCloud) — Menu Bar агент macOS (`Direct Distribution`): `TDLibService`, `TransferEngine`, `ManifestSyncService`, `MirrorEngine`, `CacheManager`, `AppUpdaterService`, SwiftUI-окно входа, онбординга и настроек.
- [`Sources/FoldedFileProvider`](Sources/FoldedFileProvider) — sandboxed `NSFileProviderReplicatedExtension` для Finder.
- [`Sources/FoldedQuickLook`](Sources/FoldedQuickLook) — sandboxed `QLThumbnailProvider` для быстрых превью.
- [`FormalVerification`](FormalVerification) — **58 машинно-проверенных теорем на Lean 4** (`0 sorry`, `0` кастомных аксиом), доказывающих корректность нарезки чанков, шифрования, дерева папок, версионирования, миграции v1→v2, двусторонних зеркал, liveness-проверки `flock` и политики приватности канала.

---

## Установка

### Готовая сборка (рекомендуется)

1. Откройте [последний релиз на GitHub](https://github.com/IvanWithSuccess/folded-app/releases/latest) и скачайте **`FoldedCloud-<версия>-macos-arm64.dmg`**.
2. Перетащите **Folded Cloud** в папку **Программы (`/Applications`)** и запустите приложение.
3. Войдите в Telegram (по QR-коду или номеру телефона) и выберите точку хранения (новый приватный канал, существующий закрытый канал или «Избранное»).
4. Включите расширение в **Системные настройки → Основные → Объекты входа и расширения → File Providers → Folded Cloud**.

> При выходе новых версий Folded Cloud сам пришлёт системное уведомление macOS и предложит обновиться (либо обновится автоматически, если включено автообновление в **Настройки → Основные**).

---

## Сборка из исходников

### Требования
- macOS 14.0+ (Apple Silicon)
- Xcode 16+ (Swift 6)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`
- *(Опционально, для проверки доказательств)* Lean 4 (`elan`): `brew install elan-init`

### Быстрый старт

```bash
# 1. Настройте Telegram API ключи (my.telegram.org) и Apple Team ID
cp Config/Secrets.xcconfig.template Config/Secrets.xcconfig

# 2. Сгенерируйте Xcode-проект
xcodegen generate

# 3. Запустите все unit-, сценарные и adversarial security-тесты ядра
swift test --package-path Packages/FoldedCore

# 4. (Опционально) Проверьте все 58 формальных доказательств Lean 4
(cd FormalVerification && lake build)

# 5. Откройте проект в Xcode и нажмите ⌘R
open FoldedCloud.xcodeproj
```

---

## Безопасность и верификация

- **Локальное шифрование:** все новые файлы (при включённом E2EE) шифруются AES-256-GCM с уникальной солью на файл и ключами чанков через HKDF-SHA256.
- **Изоляция путей и защита от атак:** все имена, ID, пути IPC и облачные подпути зеркал проходят проверку `SafePathValidator` и `MirrorPathGuard` (защита от path traversal `..`, symlink-эксфильтрации, бесконечных циклов зеркалирования, zlib zip-бомб и SQL/FTS5-инъекций).
- **Проверка обновлений:** автообновление загружает артефакты только с доверенных HTTPS-доменов GitHub и прерывает установку при малейшем несовпадении SHA-256 или `CFBundleIdentifier`.
- **Выпуск релизов:** см. руководство [docs/RELEASING.md](docs/RELEASING.md) и историю изменений [CHANGELOG.md](CHANGELOG.md).

---

## Лицензия

Проект распространяется по лицензии **PolyForm Shield 1.0.0** — подробности в файле [LICENSE](LICENSE).

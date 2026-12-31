<div align="center">
  <img src="docs/assets/logo.png" alt="Folded Cloud Logo" width="112" height="112" />
  <h1>Folded Cloud</h1>
  <p><strong>Native macOS Virtual Cloud Drive in Finder Backed by Telegram</strong></p>
  <p>Swift 6 · Apple File Provider · TDLib · AES-256-GCM E2EE · Two-Way Mirrors · Lean 4 Formal Verification</p>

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
    <img src="https://img.shields.io/badge/Lean%204-90%20Proofs%20Verified-2EA043?style=for-the-badge" alt="Lean 4 Verified" />
    <a href="LICENSE">
      <img src="https://img.shields.io/badge/License-PolyForm%20Shield-orange?style=for-the-badge" alt="License" />
    </a>
  </p>
</div>

---

**Folded Cloud** turns your personal Telegram account into a native macOS cloud drive right inside **Finder** (under *Locations*, alongside iCloud Drive and Google Drive). No separate file-manager windows — all daily work happens directly in Finder while a lightweight Swift agent runs quietly from the macOS menu bar.

## Features

| Module | What It Does |
|---|---|
| **Native Finder Drive (`Apple File Provider`)** | Files and folders live directly in Finder, download on demand, and support Spacebar Quick Look, pre-download thumbnails, macOS Trash, and a native offline status banner (like Google Drive). |
| **End-to-End Encryption (E2EE)** | Streaming block-level **AES-256-GCM** encryption (`CryptoKit`) on your Mac before files leave the device, plus bulk encrypt/decrypt, selective folder scope, crash-safe **master key rotation**, and optional **encrypted manifest metadata (`FLDM`)** with Touch ID & Recovery Key protection. |
| **Crash-Resumable Storage Maintenance** | Upgrade legacy `v1` manifests to `v2`, unify external Telegram files and mismatched chunk sizes, with peak SSD headroom guards, `FLOOD_WAIT` / offline auto-resume, and strict protection for plain text messages, forwarded posts, and personal captions. |
| **No File Size Limits** | Constant-memory (`O(1)` RAM) streaming chunking (`StreamChunker`) supporting both standard Telegram accounts (up to 1.9 GB/chunk) and Telegram Premium (up to 3.9 GB/chunk). |
| **Two-Way Folder Mirrors (`Mac ↔ Cloud`)** | Sync selected Mac folders with the cloud in both directions (including *From Cloud to Mac* reverse mirrors across multiple Macs), SHA-256 deduplication, lossless conflict copies, and **file version history**. |
| **Storage Channel Privacy Guard** | Connects only to *Saved Messages* or private channels you created with zero extra subscribers (`memberCount == 1`). Continuously monitors for channel deletion, public usernames, or unauthorized members. |
| **Backward Compatibility (v1 → v2)** | Automatically imports and migrates legacy Folded v1 manifests (`#folded_manifest` / `manifest.json`) into the compressed v2 format without re-uploading existing files. |
| **8 System Languages** | Automatically adapts to your macOS system language: English, Russian, Ukrainian, German, French, Spanish, Simplified Chinese, and Japanese (with nearest-language & English fallback). |
| **SHA-256 Verified Auto-Updates** | Background GitHub Releases checks, native macOS notifications, and one-click or automatic updates verified against `SHA256SUMS.txt` with rollback on failure. |

---

## Architecture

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

### Project Structure

- [`Packages/FoldedCore`](Packages/FoldedCore) — Core Swift 6 library: `GRDB` SQLite WAL + FTS5, `CryptoEngine` (`FLDE` v1), `KeychainVault`, `StreamChunker`, `ManifestCodec` (v1→v2 + zip-bomb protection), `MirrorReconciler`, `StorageHubPolicy`, `SafePathValidator`, `ReleaseUpdatePolicy`, `AppGroupIPC`, and `FoldedL10n` (8 `.lproj` bundles).
- [`Sources/FoldedCloud`](Sources/FoldedCloud) — macOS Menu Bar agent (`Direct Distribution`): `TDLibService`, `TransferEngine`, `ManifestSyncService`, `MirrorEngine`, `CacheManager`, `AppUpdaterService`, and SwiftUI sign-in, onboarding, and preferences windows.
- [`Sources/FoldedFileProvider`](Sources/FoldedFileProvider) — Sandboxed `NSFileProviderReplicatedExtension` for Finder integration.
- [`Sources/FoldedQuickLook`](Sources/FoldedQuickLook) — Sandboxed `QLThumbnailProvider` for fast Finder previews.
- [`FormalVerification`](FormalVerification) — **90 machine-checked Lean 4 theorems** (`0 sorry`, `0` custom axioms) proving chunking conservation, encryption layout, folder tree acyclicity, versioning, v1→v2 migration, two-way mirror non-destructiveness, `flock` liveness, channel privacy, storage maintenance non-interference, and multi-Mac key-rotation safety invariants.

---

## Installation

### Prebuilt Release (Recommended)

1. Open the [latest GitHub Release](https://github.com/IvanWithSuccess/folded-app/releases/latest) and download **`FoldedCloud-<version>-macos-arm64.dmg`**.
2. Drag **Folded Cloud** into **`/Applications`** and launch it.
3. Sign in to Telegram (via QR code or phone number) and pick your storage hub (new private channel, existing solo private channel, or Saved Messages).
4. Enable the Finder extension in **System Settings → General → Login Items & Extensions → File Providers → Folded Cloud**.

> Whenever a new version ships, Folded Cloud delivers a native macOS notification and updates seamlessly (or automatically if enabled under **Settings → General**).

---

## Building from Source

### Requirements
- macOS 14.0+ (Apple Silicon)
- Xcode 16+ (Swift 6)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`
- *(Optional, to verify formal proofs)* Lean 4 (`elan`): `brew install elan-init`

### Quick Start

```bash
# 1. Configure Telegram API credentials (my.telegram.org) and Apple Team ID
cp Config/Secrets.xcconfig.template Config/Secrets.xcconfig

# 2. Generate the Xcode project
xcodegen generate

# 3. Run all unit, scenario, localization, and security tests
swift test --package-path Packages/FoldedCore

# 4. (Optional) Verify all 90 Lean 4 formal proofs
(cd FormalVerification && lake build)

# 5. Open the project in Xcode and press ⌘R
open FoldedCloud.xcodeproj
```

---

## Security & Verification

- **Local Encryption:** All new files (when E2EE is enabled) are encrypted with AES-256-GCM using a unique per-file salt and HKDF-SHA256 chunk keys.
- **Path Isolation & Hardening:** All filenames, identifiers, IPC paths, and mirror subpaths are validated by `SafePathValidator` and `MirrorPathGuard` (blocking `..` traversal, symlink exfiltration, infinite mirror feedback loops, zlib zip-bombs, and SQL/FTS5 injection).
- **Verified Updates:** The built-in updater accepts downloads strictly from trusted GitHub HTTPS origins and aborts installation on any `SHA-256` or `CFBundleIdentifier` mismatch.
- **Changelog:** See [CHANGELOG.md](CHANGELOG.md).

---

## License

Folded Cloud is licensed under the **PolyForm Shield 1.0.0** license — see [LICENSE](LICENSE) for details.

# Changelog

All notable changes to **Folded Cloud (macOS · Swift)** are documented in this file.
Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versioning adheres to [Semantic Versioning](https://semver.org/).

## [2.1.0] — 2026-12-31

### Added
- **Manifest v2 Upgrade & Rebuild:** Added an optional **Format & Maintenance** section in *Settings → Storage* showing manifest health (`v2` vs legacy `v1`) with one-click manifest pull-merge/rebuild and explicit opt-in cleanup of archived `#folded_manifest` v1 messages.
- **Complete E2EE Vault Management (Bulk Encrypt/Decrypt, Selective Folder Scope, Crash-Safe Key Rotation & Encrypted Manifests):**
  - Added **Bulk Encryption Maintenance** in *Settings → Encryption* to encrypt open files, decrypt encrypted files, or **rotate the master key** with an append-only Keychain retired key ring (`active` + `pending` + up to 16 archived keys so files stay readable even across cancelled/repeated rotations), plus an explicit Recovery Key backup confirmation guard before bulk encryption or rotation. Key promotion strictly blocks if any file failed (with one-click **Retry Failed**), forces historical encrypted versions to be rotated together, catches up any new encrypted files uploaded during pause before switching keys, unconditionally archives staged keys on cancellation, and displays the new Recovery Key immediately on completion.
  - Added **Selective Folder Scope** inside the maintenance wizard to encrypt, decrypt, or reformat a specific folder subtree (e.g., *Documents*) instead of the entire cloud drive.
  - Added optional **Encrypted Manifest Metadata (`FLDM` AES-256-GCM)** toggle in *Settings → Encryption* with an explicit confirmation dialog explaining zero-knowledge tradeoffs, multi-Mac Recovery Key entry, and fail-closed online upload verification — backed by a strict **anti-wipe manifest lock** (`isLockedByEncryptedManifest`) that prevents an un-unlocked second Mac from ever overwriting a remote encrypted manifest or silently downgrading to plaintext.
- **Unified Storage Format Migration (`CloudMaintenanceEngine`):** Added an interactive maintenance wizard in *Settings → Storage* to normalize legacy `v1`/missing-SHA files, non-forwarded external Telegram files, and mismatched chunk-size files into uniform Folded v2 chunks — smartly skipping small single-chunk files and already-normalized files, pruning stale tail chunks on peer Macs after consolidation, protecting concurrent Finder/multi-Mac edits with optimistic concurrency checks, and showing realistic **estimated completion times** accounting for both transfer throughput and Telegram API pacing.
- **Crash-Resumable, Network-Aware Maintenance Checkpoints (`v8_maintenance_jobs`):** Persists per-file progress and deferred cleanup queues in SQLite so sudden disconnects, Mac sleep/battery loss, app quits, or manual pauses await clean task teardown, never falsely mark cancelled transfers as failed, and automatically re-reconcile folder mirrors on pause/resume/completion. Also prevents automatic app-update relaunches mid-maintenance and eliminates conflict-copy loops on peer Two-Way Mirrors when a Recovery Key has not yet been imported.
- **Strict Non-Interference Safety Gates, Peak SSD Preflight & Lean 4 Proofs (`StorageMaintenance.lean`, `FormalVerification/README.md`):** Formally verified 31 new Lean 4 theorems (**90 total machine-checked proofs** across 9 modules with zero `sorry`/axioms) guaranteeing that plain text messages, forwarded posts (`forwardInfo != nil`), personal captions, refcounted chunks, and uncommitted-manifest originals are never modified or deleted; proving rotation completeness gating, anti-wipe manifest push blocking, append-only retired key ring retention, multi-Mac tail-chunk pruning, clock-skew metadata atomicity, optimistic concurrency safety, zero-spam download-first mirror conflicts, and `FLDM` chat-bound AAD security; and proving that `DiskSpaceGuard.requiredMaintenancePeakBytes` covers both download staging and upward re-chunking/E2EE overhead.

### Changed
- **Unified Apple System Settings Design for Mirrors Tab (`MirrorsView`):** Rebuilt the Mirrors tab to share the exact same centered `660pt` layout, `SettingsGroup` rounded card (`cornerRadius: 12`), `28×28` gradient SF Symbol tiles, inset row dividers, and section header/footer typography as the General, Storage, and Encryption tabs — replacing the stacked sub-header, scattered pill badges, and blue link rows with a clean inline status indicator, `Versions…` button, toggle switch, and compact `⋯` actions menu. Also displays friendly folder names such as `iCloud Drive` instead of raw container IDs like `com~apple~CloudDocs`.

## [2.0.9] — 2026-12-31

### Changed
- **Profile Badge Shows Total Cloud Storage Usage:** Replaced the chunk-size label next to the user's account name in Settings with the live total occupied virtual disk volume (`Standard · 5.49 GB` / `Premium · 5.49 GB`, localized across all 8 languages), hydrated immediately from SQLite on launch.
- **Breathing Room for Localized Settings Tabs:** Widened the Preferences segmented tab bar (`428–480pt`) and ideal window width (`790 × 550`) so Russian, Ukrainian, German, French, and Spanish tab titles sit comfortably with generous horizontal margins.
- **Centered Menu Bar Synced Status:** Centered the idle *"All files synced"* status and disk summary horizontally and vertically inside the fixed-height Menu Bar popover slot, preserving zero-jump stability during active transfers.
- **Redesigned Native Startup & Workspace Loading Screen (`StartupSplashView`):** Replaced the old login-card spinner box on launch with a clean, Apple-native startup splash featuring a softly breathing app icon halo, sleek animated capsule progress bar, smoothly cross-fading status copy, and immediate matching window geometry for returning users (eliminating login-screen flashes and window size jumps on launch).

## [2.0.8] — 2026-12-30

### Fixed
- **Stable FileProvider `itemIdentifier` Across File Versions (`canonicalRootID`):** `FileProviderItem` and `FileProviderExtension` now expose and resolve the immutable version-family root ID (`versionOf ?? id`) across `v1 → v2 → v3` edits and version restores — preserving identity during Finder `modifyItem` saves (`⌘S`) and preventing phantom duplicate items in `fileproviderd`.
- **Multi-Mac Permanent Deletion Tombstones (`v7_deletion_tombstones`):** Emptying Trash on one Mac now records compact 90-day `FoldedDeletionTombstone` entries inside `FoldedManifestV2` (100% backward-compatible with earlier `v2` manifests), purges deleted files/folders on peer Macs, emits `NSFileProviderChangeObserver.didDeleteItems`, and prevents stale manifests from resurrecting "zombie" entries whose Telegram chunks were deleted.
- **Pull-Merge Before Manifest Push:** `ManifestSyncService.pushManifestNow()` checks for and merges any newer remote `#folded_manifest_v2` snapshot before exporting and publishing, eliminating multi-Mac race overwrites during concurrent uploads or wake-from-sleep.
- **E2EE Read-Key Retention & Missing-Key Notification:** Disabling E2EE for new uploads now retains the stored Keychain master key for decrypting previously encrypted files, and attempting to open an encrypted file on a second Mac without an imported Recovery Key triggers a clickable macOS notification opening the **Encryption** settings tab.
- **Automatic Stale `tmp/` Sweep:** Added `CacheManager.cleanupStaleTempFiles` (running on startup and every 30 minutes) to remove temporary `fp-*` / staging files older than 1 hour without disturbing active transfers.
- **Zero-Upload Chunk Reuse & In-Flight Write-Stability Guard:** Renaming, moving, or duplicating unencrypted files in mirrors/Finder reuses verified Telegram chunks in `<1ms` without re-uploading bytes, and `TransferEngine.uploadFile` verifies `(size, mtime)` stability after chunking so half-rendered files modified mid-read are never committed.
- **Unicode Case-Insensitive APFS Resolution:** `DatabaseManager.findCurrentFile` and `MirrorEngine.reconcileRule` now handle case-insensitive Unicode/Cyrillic filenames cleanly, preventing overwrite ping-pong on default macOS APFS volumes.
- **Custom Chunk Size Persistence Across Premium & Non-Premium Sessions:** Explicit chunk-size choices (`500 MB`, `1 GB`, `1.9 GB`) selected by Telegram Premium users are now preserved across app restarts instead of resetting to `3.9 GB`, and expired Premium sessions automatically clamp a saved `3.9 GB` selection down to `1.9 GB`.

## [2.0.7] — 2026-12-28

### Fixed
- **Finder `serverUnreachable` (`FP -1004`), Preview/QuickTime Timeouts (`ETIMEDOUT`), and Eviction Failures on Large Libraries (10,000+ Files):**
  - Made `DatabaseManager.importManifestSnapshot` strictly differential: pre-loads existing rows in RAM and skips unchanged folders, files, chunks, and notes with **0 SQLite writes** and **0 `change_seq` bumps** (previously re-wrote all 16,000+ rows in a single exclusive SQLite transaction every 45 seconds, triggering 5s `SQLITE_BUSY` timeouts in `FoldedFileProvider` and flooding `fileproviderd` with 16,000+ bogus item updates).
  - Updated `ManifestSyncService.pullManifest` to skip re-downloading/importing already-applied `manifest_message_id` snapshots and only signal `fileproviderd` when actual changes (`changedCount > 0`) were imported.
  - Increased SQLite `busyMode` timeout to `15s`, throttled `AppGroupIPCServer` progress SQLite writes to `200ms`, moved `FileProviderExtension.fetchContents` cache-hit LRU touch off the critical path, and added paginated `.workingSet` enumeration (`500` items/page) for large libraries.
- **UI Freeze When Changing Stream Concurrency (`maxConcurrentChunks`) or Chunk Size:** Debounced performance setting saves (`250ms`), moved SQLite writes off `@MainActor`, removed unnecessary Keychain reads (`loadMasterKey`) on concurrency changes, and skipped `cacheManager.updateMaxCacheBytes` eviction scans unless the cache limit actually changed.
- **LaunchAgent Attribution in macOS Login Items:** Updated `AutostartManager` to reference the direct `Folded Cloud.app/Contents/MacOS/Folded Cloud` executable with `AssociatedBundleIdentifiers: ["com.folded.cloud"]` so macOS Background Task Management attributes the login agent directly to Folded Cloud under *Allow in the Background*.

## [2.0.6] — 2026-12-28

### Fixed
- **Launch at Login (`Operation not permitted`) on Ad-Hoc GitHub Builds:** Added `AutostartManager` with a two-tier macOS autostart strategy — attempts `SMAppService.mainApp.register()` first (for Developer ID builds), and seamlessly falls back to a standard User LaunchAgent (`~/Library/LaunchAgents/com.folded.cloud.autostart.plist`) when macOS rejects ad-hoc signatures with `Operation not permitted`. Also supports `--background` silent Menu Bar startup at login without popping open the Settings window.

## [2.0.5] — 2026-12-28

### Performance
- **Zero-MainActor-Blocking Mirror Sync:** Moved `AppModel.handleMirroredFileUpload` / `handleMirroredFileDownload`, mirror folder enumeration, SQLite stats/mirror queries, and SHA-256 hashing completely off `@MainActor` onto background `.utility` threads (Apple Silicon Efficiency Cores), and removed synchronous SQLite calls from `MirrorsView.body`.
- **Eliminated Double SHA-256 Hashing & Added Persistent `stat()` Fast-Path (`v6_mirror_stat_cache`):** `MirrorEngine` now computes SHA-256 once off-actor and forwards `precomputedSHA256` directly to `TransferEngine.uploadFile`, while persisting `(last_local_size, last_local_mtime)` in `mirror_file_state` so unchanged files skip in microseconds across app restarts without disk reads.
- **Pipelined Bounded Concurrency for Mirror Uploads:** `MirrorEngine.reconcileRule` now uploads up to 3 files concurrently with lock-serialized cloud subfolder creation, maintaining high Telegram upload throughput without spiking CPU or RAM.
- **UI, Progress & Finder Signal Coalescing:** Throttled `TransferEngine` progress updates (~150 ms inside `ChunkProgressBox`), `MirrorEngine` counter notifications (~400 ms), `AppModel` daemon state reloads (~400 ms), and `FileProviderRegistrar.scheduleSignalChanges()` (~450 ms) for mirror bursts, while skipping redundant `cache/` copying for local mirror files and optimizing `DatabaseManager.listSubtreeFiles` to eliminate N+1 version-count SQL queries.

## [2.0.4] — 2026-12-28

### Fixed
- **Menu Bar Popover Height Jump & Stuck Borders:** Stabilized `MenuBarContentView` by placing the dynamic status and active-transfers area into a fixed-height container (`76pt` with an internal `ScrollView`) and disabling implicit vertical frame animations inside `MenuBarExtra(.window)`. Rapid transfer updates during large folder mirror syncs no longer stretch the popover or leave empty white strips at the top/bottom.
- **Large-File Downloads Exceeding Local SSD Cache Limit:** Fixed a self-eviction bug where downloading a file larger than the configured local SSD cache limit (e.g., a 10 GB file with a 2 GB cache limit) caused `CacheManager` to immediately evict the freshly assembled file before handing it to Finder. Files larger than `maxCacheBytes` now bypass `cache/` completely without disturbing existing cached files.
- **Sequential Streaming Reassembly & Immediate TDLib Chunk Cleanup:** Multi-chunk downloads that exceed the cache limit or run on tight free disk space now stream sequentially chunk-by-chunk (`StreamChunker.appendChunk`) and immediately delete each raw TDLib chunk (`deleteFile`) after decrypting/appending — reducing peak temporary SSD usage for a 10 GB download from ~30 GB down to ~12.2 GB.
- **Preflight Disk Space Guard & Safe Cleanup on `ENOSPC`:** Added `DiskSpaceGuard` (with 256 MiB safety headroom) before downloading. When free SSD space is tight, Folded Cloud first reclaims space from its own LRU cache automatically; if Mac storage is still insufficient, it fails fast before downloading 1 byte and displays a localized alert across all 8 languages, while automatically cleaning up partial files on cancellation or disk-full errors.

## [2.0.3] — 2026-12-27

### Fixed
- **Finder Drive Random Disconnect After Reopening Settings:** Guarded `AppModel.bootstrap()` with `hasBootstrapped` so closing and reopening the Settings window never recreates `AppGroupIPCServer` or drops `host_running.lock`. Added retry + self-healing `ensureHostLock()` in `AppGroupIPCServer` so a transient Finder `LOCK_SH` probe can never leave the host lock unacquired.
- **Two-Way Mirror Deleted Files Returning Locally:** Updated `MirrorReconciler.decide` (and formally proved in `TwoWayMirror.lean`) so locally deleted files whose cloud version is unchanged (`cloudSHA == lastSyncedSHA`) stay deleted on Mac while preserving the cloud copy (non-destructive). Genuinely new cloud files or updates from another Mac still download automatically.
- **Finder "Remove Download" (`Resource busy`):** Set explicit `NSFileProviderContentPolicy.downloadLazilyAndEvictOnRemoteUpdate` + folder `.allowsEvicting` on `FileProviderItem`, and fast-pathed metadata-only `modifyItem` calls (`lastUsedDate` / `extendedAttributes`) so Finder previews never mark files dirty/non-evictable.
- **Auto-Updater Clean Shutdown & Relaunch:** Dismisses modal sheets before calling `NSApp.terminate(nil)` (which macOS AppKit otherwise ignores while a sheet is open), cleanly shuts down Finder/IPC/TDLib before spawning the swap helper, guarantees exit before replacing the `.app` bundle, and removes `/usr/bin/open -n` so updates never leave a hung process or spawn a duplicate second Menu Bar instance.
- **Single-Instance Guard:** Prevents launching a second `Folded Cloud` process (and duplicate Menu Bar icon) if one is already running, activating the existing instance instead.
- **Update Sheet Polish:** Strips GitHub auto-generated HTML comments, renders Markdown release notes cleanly, and prevents button label truncation (`Update and Relaunch`).

## [2.0.2] — 2026-12-27

### Fixed
- **Finder Virtual Drive Connectivity on Ad-Hoc macOS 15+ Builds:** Added the `com.apple.security.temporary-exception.files.home-relative-path.read-write` entitlement (`/Library/Application Support/FoldedCloud/`) to `FoldedFileProvider.appex` and updated `AppPaths.resolved` to use `getpwuid(getuid())` for the shared fallback directory whenever a Team-prefixed App Group is unavailable. Both the Host App and the sandboxed File Provider extension now read/write the exact same SQLite WAL database, `host_running.lock`, and staging directory on unsigned/ad-hoc GitHub Releases — fixing the false *"Only syncs while Folded Cloud is running"* banner in Finder.
- **CI Test Stability:** Widened the parallel CI wall-clock assertion in `SyncAndIPCScenarioTests` (`< 5s` vs `60s` hang timeout) to prevent transient CPU-contention flakes on Intel GitHub Actions runners.

## [2.0.1] — 2026-12-27

### Added
- **8-Language System Localization:** Automatic macOS system language support for English (`en`), Russian (`ru`), Ukrainian (`uk`), German (`de`), French (`fr`), Spanish (`es`), Simplified Chinese (`zh-Hans`), and Japanese (`ja`) with regional matching, nearest-language family fallback, and English fallback.
- **Bilingual Documentation Website:** Default English site with instant EN/RU switcher and fixed high-contrast numbered guide pins.

### Fixed
- **macOS 15+ Ad-Hoc Container Permissions:** `AppPaths.resolved` now probes real directory writeability before adopting the App Group container, falling back cleanly to `~/Library/Application Support/FoldedCloud` when macOS blocks unsigned App Group writes — fixing the startup `cache` permission error and ensuring QR / phone sign-in loads immediately.
- **Sign-In Window Initial Sizing:** Enforced exact `460×590` auth window dimensions on first launch and moved toast banners into `.overlay` so notifications never stretch window height.
- **Startup Error Surfacing:** `AppModel.bootstrap()` now transitions `authState` to `.error` on TDLib initialization failures instead of spinning indefinitely.

## [2.0.0] — 2026-12-27

### Added
- **Native macOS Swift 6 + Apple File Provider Architecture:** Virtual drive integrated directly into Finder alongside iCloud Drive, paired with a quiet Menu Bar agent without a Dock icon.
- **TDLib 1.8.71 Integration:** QR code sign-in (with confirmation feedback) and phone + 2FA sign-in, plus automatic Telegram Premium tier detection (1.9 GB / 3.9 GB per chunk).
- **Streaming AES-256-GCM End-to-End Encryption (`CryptoKit`):** Master key stored in macOS Keychain with Touch ID reveal and Recovery Key export/import.
- **Two-Way Non-Destructive Folder Mirrors (`Mac ↔ Cloud`):** Supports both *Mac → Cloud* and *Cloud → Mac* mirrors for multi-Mac workflows, SHA-256 3-way reconciliation, lossless conflict copies, automatic pause when a cloud folder is trashed in Finder, and full **file version history**.
- **Native Offline Status Banner:** Immediately disconnects the File Provider domain with a clear status banner when Folded Cloud is closed or terminated (POSIX `flock` liveness detection).
- **Folded v1 Backward Compatibility:** Automatic migration of legacy `#folded_manifest` / `manifest.json` manifests and previously uploaded files without re-uploading.
- **Storage Channel Privacy Guard:** Restricts connections to creator-owned private solo channels (`memberCount == 1`) and monitors live for extra members, public usernames, or channel deletion.
- **GitHub Releases Auto-Updater:** Background update checks, native macOS notifications, mandatory `SHA256SUMS.txt` verification, and rollback-safe atomic app replacement.
- **GitHub Actions CI/CD:** Automated Lean 4 proof verification, core/app test suites, `arm64` DMG/ZIP/SHA256SUMS packaging, and release publishing.

### Security & Formal Verification
- **58 Machine-Checked Lean 4 Theorems** (`0 sorry`, `0` custom axioms) verifying critical storage, crypto, sync, liveness, and privacy invariants.
- Hardened against path traversal (`..`), symlink attacks, mirror feedback loops (`MirrorPathGuard`), zlib zip-bombs (`boundedDecompressZlib`), IPC path injection, E2EE header truncation, and cross-chat manifest leaks.

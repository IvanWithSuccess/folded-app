# Formal Verification (Lean 4)

This directory contains **90 machine-checked Lean 4 theorems** (`0 sorry`, `0` custom axioms) formally verifying the storage, cryptography, multi-Mac synchronization, folder mirror reconciliation, crash recovery, and non-interference invariants of **Folded Cloud**.

Every push and pull request builds the entire proof suite in CI (`.github/workflows/ci.yml` and `.github/workflows/release.yml`) and fails if any proof breaks or if any `sorry` or `axiom` appears.

## Running Verification Locally

```bash
cd FormalVerification
lake build
```

---

## Proof Modules & Swift Correspondence

| Lean 4 Module | Theorems | Verified Swift Subsystem | Key Proven Properties |
| :--- | :---: | :--- | :--- |
| `FoldedProofs/Chunking.lean` | 9 | `StreamChunker.swift`, `ChunkConstants.swift` | Strict positivity (`0 < maxChunkSize`), Standard (`1.9 GB`) & Premium (`3.9 GB`) tier upper bounds, exact byte-sum conservation (`∑ plainSize = totalSize`), contiguity of offsets, non-empty chunk plans (including `0`-byte files). |
| `FoldedProofs/CryptoLayout.lean` | 8 | `CryptoEngine.swift` (`FLDE` AES-256-GCM) | Per-block 96-bit GCM nonce injectivity across `(fileSalt, chunkIndex, blockIndex)` (zero nonce reuse), exact encrypted block contiguity, exact total ciphertext size formula, soundness of random-access byte-range (`Range`) to GCM-block mapping for streaming playback. |
| `FoldedProofs/FolderTree.lean` | 7 | `DatabaseManager.swift` (Folders, Trash & Refcounting) | Transitivity of ancestor reachability, cycle rejection when moving a folder into itself or a descendant, acyclicity preservation, recursive subtree visibility on soft-delete/restore, reference-counted Telegram chunk deletion safety (`refCount = 0`). |
| `FoldedProofs/VersioningAndSync.lean` | 8 | `DatabaseManager.swift`, `CacheManager.swift` | Single-`isCurrentVersion` invariant across `saveNewFileVersion` and `restoreFileVersion`, Last-Writer-Wins (`updatedAt`) merge monotonicity & protection of newer local edits, strict `change_seq` monotonicity for Apple `FileProvider` anchors, byte conservation & cap compliance of LRU SSD cache eviction. |
| `FoldedProofs/LivenessAndDisconnect.lean` | 7 | `AppGroupIPC.swift`, `FileProviderRegistrar.swift`, `MirrorEngine.swift` | Exact POSIX `flock` (`LOCK_EX` vs non-blocking `LOCK_SH \| LOCK_NB`) host-daemon liveness detection without polling or deadlocks, zero client-vs-client lock contention, immediate Finder offline banner state transitions, `stat()` `(size, mtime)` fingerprint deduplication. |
| `FoldedProofs/ManifestMigration.lean` | 6 | `ManifestCodec.swift` (`v1 → v2` Migration) | Injectivity and bit-shift round-trip (`id << 20`) of MTProto-to-TDLib message ID remapping, disjointness between private channel IDs (`-100...`) and Saved Messages, consecutive zero-based chunk re-indexing during `v1` manifest upgrade. |
| `FoldedProofs/TwoWayMirror.lean` | 8 | `MirrorReconciler.swift` (`Mac ↔ Cloud`) | Strictly additive non-destructive reconciliation (never deletes local or cloud files), `.uploadOnly` local-disk immutability, zero-transfer `.inSync` reconnect on matching SHA-256, clean fast-forward local/cloud updates, zero-loss conflict preservation (`conflictKeepBothDownloadCloud`), non-resurrection of locally deleted files when cloud SHA is unchanged. |
| `FoldedProofs/StorageHubSecurity.lean` | 6 | `StorageHubPolicy.swift`, `TDLibService.swift` | Eligibility restricted strictly to creator-owned private solo channels (`memberCount == 1`, no `@username`, no linked discussion group), fail-closed rejection of unknown `memberCount == 0`, live leak warnings whenever outsiders join or a channel becomes public/deleted. |
| `FoldedProofs/StorageMaintenance.lean` | 31 | `StorageMaintenancePolicy.swift`, `ManifestSyncService.swift`, `KeychainVault.swift`, `DiskSpaceGuard.swift` | **Non-interference:** plain text messages, forwarded posts, personal captions, refcounted chunks, uncommitted manifests, and non-opted-in external originals are *never* deleted or modified. **Crash & SSD safety:** SQLite `inProgress → pending` recovery conserves total files; `requiredMaintenancePeakBytes` covers both download staging and upward re-chunking + E2EE overhead. **E2EE Vault & Multi-Mac:** selective folder subtree isolation; dual-key & append-only retired key ring readability across rotation, pause, and cancel; `FLDM` encrypted manifest key requirement, chat-bound AAD replay rejection, and anti-wipe push lock (`isLockedByEncryptedManifest`); rotation promotion completeness gating (`failed = 0 ∧ pending = 0 ∧ unrotatedNew = 0`); multi-Mac tail-chunk pruning on consolidation; atomic `FileRecord`+`chunks` clock-skew protection; optimistic concurrency conflict abort; download-first zero-spam mirror conflict resolution. |


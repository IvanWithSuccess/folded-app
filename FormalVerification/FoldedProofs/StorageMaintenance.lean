/-!
# Formal Proofs for Cloud Storage Maintenance, Bulk Encryption & Non-Interference (`StorageMaintenancePolicy`)

Corresponds to:
- `Packages/FoldedCore/Sources/FoldedCore/Sync/StorageMaintenancePolicy.swift`
- `Packages/FoldedCore/Sources/FoldedCore/Database/DatabaseManager.swift` (`v8_maintenance_jobs`)
- `Sources/FoldedCloud/Services/ManifestSyncService.swift` (`CloudMaintenanceEngine`)

We formally prove:
1. `text_never_deleted`: Pure text / non-media messages (`isMediaOrDocument = false`) can NEVER be deleted.
2. `forwarded_never_deleted`: Forwarded Telegram posts (`isForwarded = true`) can NEVER be deleted.
3. `personal_caption_never_deleted`: Messages with user-written captions (`hasPersonalCaption = true`) can NEVER be deleted.
4. `referenced_chunk_never_deleted`: Any chunk still referenced by another file or version (`refCount > 0`) can NEVER be deleted.
5. `uncommitted_manifest_never_deletes`: No old chunk message can EVER be deleted before the updated `v2` manifest is committed (`manifestCommitted = false`).
6. `external_original_protected_by_default`: External Telegram files are NEVER deleted unless the user explicitly opts in (`allowDeleteExternal = true`).
7. `forwarded_or_text_blocks_modify`: A chunk that is pure text or forwarded strictly prevents modification/encryption of that file.
8. `crash_recovery_conserves_total`: Resetting `inProgress` items to `pending` after crash/power loss strictly preserves the total file count and clears `inProgress` to `0`.
9. `encrypt_idempotent`: Already-encrypted files are NEVER re-selected by `.encryptAll`.
10. `decrypt_idempotent`: Already-plaintext files are NEVER re-selected by `.decryptAll`.
11. `small_single_chunk_never_rechunked`: Single-chunk files with `size ≤ targetChunkSize` NEVER trigger needless re-chunking.
-/

namespace FoldedProofs.StorageMaintenance

structure MessageSafety where
  isMediaOrDocument  : Bool
  isForwarded        : Bool
  hasPersonalCaption : Bool
  deriving DecidableEq

inductive MaintenanceOp where
  | encryptAll
  | decryptAll
  | reformatStorage
  deriving DecidableEq

structure CheckpointCounts where
  done       : Nat
  skipped    : Nat
  failed     : Nat
  inProgress : Nat
  pending    : Nat
  deriving DecidableEq

def CheckpointCounts.total (c : CheckpointCounts) : Nat :=
  c.done + c.skipped + c.failed + c.inProgress + c.pending

def recoverInterrupted (c : CheckpointCounts) : CheckpointCounts :=
  { done       := c.done
  , skipped    := c.skipped
  , failed     := c.failed
  , inProgress := 0
  , pending    := c.pending + c.inProgress }

def canModifyChunk (info : MessageSafety) : Bool :=
  info.isMediaOrDocument && !info.isForwarded

def canSafelyDeleteOriginal
    (info                : MessageSafety)
    (isExternalFile      : Bool)
    (allowDeleteExternal : Bool)
    (remainingRefCount   : Nat)
    (manifestCommitted   : Bool) : Bool :=
  manifestCommitted &&
  decide (remainingRefCount = 0) &&
  info.isMediaOrDocument &&
  !info.isForwarded &&
  !info.hasPersonalCaption &&
  (!isExternalFile || allowDeleteExternal)

def needsRechunking (fileSize chunkSize targetChunkSize chunkCount : Nat) : Bool :=
  (decide (fileSize > targetChunkSize) && decide (chunkSize ≠ targetChunkSize)) ||
  (decide (chunkCount > 1) && decide (chunkSize ≠ targetChunkSize))

def isEligibleForCryptoOp (op : MaintenanceOp) (isEncrypted : Bool) : Bool :=
  match op with
  | .encryptAll      => !isEncrypted
  | .decryptAll      => isEncrypted
  | .reformatStorage => true

/-- Theorem 1: Non-file / text messages (`isMediaOrDocument = false`) can NEVER be deleted. -/
theorem text_never_deleted
    (info : MessageSafety) (hText : info.isMediaOrDocument = false)
    (isExt allowExt : Bool) (refs : Nat) (committed : Bool) :
    canSafelyDeleteOriginal info isExt allowExt refs committed = false := by
  unfold canSafelyDeleteOriginal
  simp [hText]

/-- Theorem 2: Forwarded Telegram messages (`isForwarded = true`) can NEVER be deleted. -/
theorem forwarded_never_deleted
    (info : MessageSafety) (hFwd : info.isForwarded = true)
    (isExt allowExt : Bool) (refs : Nat) (committed : Bool) :
    canSafelyDeleteOriginal info isExt allowExt refs committed = false := by
  unfold canSafelyDeleteOriginal
  simp [hFwd]

/-- Theorem 3: Messages carrying personal captions (`hasPersonalCaption = true`) can NEVER be deleted. -/
theorem personal_caption_never_deleted
    (info : MessageSafety) (hCap : info.hasPersonalCaption = true)
    (isExt allowExt : Bool) (refs : Nat) (committed : Bool) :
    canSafelyDeleteOriginal info isExt allowExt refs committed = false := by
  unfold canSafelyDeleteOriginal
  simp [hCap]

/-- Theorem 4: Any chunk still referenced by another file or historical version (`refCount > 0`) can NEVER be deleted. -/
theorem referenced_chunk_never_deleted
    (info : MessageSafety) (isExt allowExt : Bool) (refs : Nat) (hRef : refs > 0) (committed : Bool) :
    canSafelyDeleteOriginal info isExt allowExt refs committed = false := by
  unfold canSafelyDeleteOriginal
  have hNe : refs ≠ 0 := by omega
  simp [hNe]

/-- Theorem 5: Deletion is STRICTLY blocked until the updated v2 manifest is committed in Telegram. -/
theorem uncommitted_manifest_never_deletes
    (info : MessageSafety) (isExt allowExt : Bool) (refs : Nat) :
    canSafelyDeleteOriginal info isExt allowExt refs false = false := by
  rfl

/-- Theorem 6: External Telegram files are NEVER deleted unless the user explicitly enables `allowDeleteExternal`. -/
theorem external_original_protected_by_default
    (info : MessageSafety) (refs : Nat) (committed : Bool) :
    canSafelyDeleteOriginal info true false refs committed = false := by
  unfold canSafelyDeleteOriginal
  simp

/-- Theorem 7: Any pure text or forwarded chunk strictly blocks file modification/encryption. -/
theorem forwarded_or_text_blocks_modify
    (info : MessageSafety) (hProt : info.isMediaOrDocument = false ∨ info.isForwarded = true) :
    canModifyChunk info = false := by
  unfold canModifyChunk
  cases hProt with
  | inl hText => simp [hText]
  | inr hFwd  => simp [hFwd]

/-- Theorem 8: Crash/power-loss recovery strictly conserves total file count and leaves zero `inProgress` items. -/
theorem crash_recovery_conserves_total (c : CheckpointCounts) :
    (recoverInterrupted c).total = c.total ∧ (recoverInterrupted c).inProgress = 0 := by
  unfold recoverInterrupted CheckpointCounts.total
  dsimp
  omega

/-- Theorem 9: Bulk encryption is strictly idempotent — already-encrypted files are never re-selected. -/
theorem encrypt_idempotent :
    isEligibleForCryptoOp .encryptAll true = false := by
  rfl

/-- Theorem 10: Bulk decryption is strictly idempotent — already-plaintext files are never re-selected. -/
theorem decrypt_idempotent :
    isEligibleForCryptoOp .decryptAll false = false := by
  rfl

/-- Theorem 11: Small single-chunk files (`size ≤ targetChunkSize` and `chunkCount ≤ 1`) are NEVER needlessly re-chunked. -/
theorem small_single_chunk_never_rechunked
    (fileSize chunkSize targetChunkSize chunkCount : Nat)
    (hSmall : fileSize ≤ targetChunkSize)
    (hSingle : chunkCount ≤ 1) :
    needsRechunking fileSize chunkSize targetChunkSize chunkCount = false := by
  unfold needsRechunking
  have h1 : ¬(fileSize > targetChunkSize) := by omega
  have h2 : ¬(chunkCount > 1) := by omega
  simp [h1, h2]

def requiredMaintenancePeakBytes
    (fileSize maxOldChunk targetChunk e2eeOverhead headroom : Nat) : Nat :=
  fileSize + max maxOldChunk (min fileSize targetChunk + e2eeOverhead) + headroom

/-- Theorem 12: Peak maintenance disk check ALWAYS covers sequential download staging (`fileSize + maxOldChunk + headroom`). -/
theorem maint_peak_covers_download
    (fileSize maxOldChunk targetChunk e2eeOverhead headroom : Nat) :
    fileSize + maxOldChunk + headroom ≤
      requiredMaintenancePeakBytes fileSize maxOldChunk targetChunk e2eeOverhead headroom := by
  unfold requiredMaintenancePeakBytes
  omega

/-- Theorem 13: Peak maintenance disk check ALWAYS covers upload re-chunking + E2EE (`fileSize + min(fileSize, targetChunk) + e2eeOverhead + headroom`). -/
theorem maint_peak_covers_upload
    (fileSize maxOldChunk targetChunk e2eeOverhead headroom : Nat) :
    fileSize + (min fileSize targetChunk + e2eeOverhead) + headroom ≤
      requiredMaintenancePeakBytes fileSize maxOldChunk targetChunk e2eeOverhead headroom := by
  unfold requiredMaintenancePeakBytes
  omega

/-- Theorem 14: Enlarging `targetChunk` (e.g. 500 MB -> 3.9 GB) monotonically preserves or raises the peak SSD requirement. -/
theorem maint_peak_monotone_in_target
    (fileSize maxOldChunk t1 t2 e2eeOverhead headroom : Nat) (hLe : t1 ≤ t2) :
    requiredMaintenancePeakBytes fileSize maxOldChunk t1 e2eeOverhead headroom ≤
      requiredMaintenancePeakBytes fileSize maxOldChunk t2 e2eeOverhead headroom := by
  unfold requiredMaintenancePeakBytes
  omega

end FoldedProofs.StorageMaintenance

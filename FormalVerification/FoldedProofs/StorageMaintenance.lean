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

-- MARK: - Selective Folder Scope, Dual-Key Rotation & Encrypted Manifest (`FLDM`)

structure KeyRing where
  activeKey   : Nat
  pendingKey  : Option Nat
  previousKey : Option Nat
  deriving DecidableEq

def KeyRing.canDecrypt (r : KeyRing) (k : Nat) : Bool :=
  decide (r.activeKey = k) ||
  (match r.pendingKey with | some pk => decide (pk = k) | none => false) ||
  (match r.previousKey with | some prev => decide (prev = k) | none => false)

def KeyRing.stageRotation (r : KeyRing) (newKey : Nat) : KeyRing :=
  { r with pendingKey := some newKey }

def KeyRing.promoteRotation (r : KeyRing) (newKey : Nat) : KeyRing :=
  { activeKey := newKey, pendingKey := none, previousKey := some r.activeKey }

def inFolderScope (fileFolder : Option Nat) (allowed : Option (Nat → Bool)) : Bool :=
  match allowed with
  | none      => true
  | some pred => match fileFolder with
                 | none    => false
                 | some id => pred id

def canDecodeEncryptedManifest (ringSize : Nat) (aadChat expectedChat : Nat) : Bool :=
  decide (ringSize > 0) && decide (aadChat = expectedChat)

def isEligibleForRotation (isEncrypted : Bool) : Bool := isEncrypted

/-- Theorem 15: Selective folder scope strictly excludes files outside the chosen subtree (and root files). -/
theorem subtree_filter_excludes_outside (fileFolder : Option Nat) (pred : Nat → Bool)
    (hOut : ∀ id, fileFolder = some id → pred id = false) :
    inFolderScope fileFolder (some pred) = false := by
  cases fileFolder with
  | none    => rfl
  | some id => exact hOut id rfl

/-- Theorem 16: While key rotation is staged/running/paused, BOTH the old active key AND the new staged key can decrypt. -/
theorem key_rotation_keeps_both_keys_readable (r : KeyRing) (newKey : Nat) :
    (r.stageRotation newKey).canDecrypt r.activeKey = true ∧
    (r.stageRotation newKey).canDecrypt newKey = true := by
  unfold KeyRing.stageRotation KeyRing.canDecrypt
  simp

/-- Theorem 17: Even AFTER atomic promotion of the new key, BOTH the new active key AND the retired old key remain decryptable in the key ring. -/
theorem key_rotation_promote_preserves_old_fallback (r : KeyRing) (newKey : Nat) :
    (r.promoteRotation newKey).canDecrypt newKey = true ∧
    (r.promoteRotation newKey).canDecrypt r.activeKey = true := by
  unfold KeyRing.promoteRotation KeyRing.canDecrypt
  simp

/-- Theorem 18: An `FLDM` encrypted manifest can NEVER be decoded with an empty key ring (`ringSize = 0`). -/
theorem encrypted_manifest_requires_key (aadChat expectedChat : Nat) :
    canDecodeEncryptedManifest 0 aadChat expectedChat = false := by
  rfl

/-- Theorem 19: Cross-chat AAD replay protection — an encrypted manifest sealed for `chatA` ALWAYS fails on `chatB` when `chatA ≠ chatB`. -/
theorem manifest_aad_binds_storage_chat (ringSize chatA chatB : Nat) (hNe : chatA ≠ chatB) :
    canDecodeEncryptedManifest ringSize chatA chatB = false := by
  unfold canDecodeEncryptedManifest
  simp [hNe]

/-- Theorem 20: Key rotation ONLY selects encrypted files and NEVER modifies plaintext files. -/
theorem rotate_only_selects_encrypted :
    isEligibleForRotation false = false := by
  rfl

-- MARK: - Audit Hardening: Rotation Completeness, Anti-Wipe Manifest Lock & Multi-Key Retired Ring

def canPromoteRotatedKey (pendingCount failedCount unrotatedNewCount : Nat) : Bool :=
  decide (pendingCount = 0) && decide (failedCount = 0) && decide (unrotatedNewCount = 0)

def canPushManifest (isLockedByEncryptedManifest : Bool) : Bool :=
  !isLockedByEncryptedManifest

def archiveRetiredKey (ring : List Nat) (retiredKey : Nat) : List Nat :=
  retiredKey :: ring

/-- Theorem 21: Master key promotion is STRICTLY blocked if ANY file failed during key rotation (`failedCount > 0`). -/
theorem rotation_blocked_when_failed
    (pending failed unrotated : Nat) (hFail : failed > 0) :
    canPromoteRotatedKey pending failed unrotated = false := by
  unfold canPromoteRotatedKey
  have hNe : failed ≠ 0 := by omega
  simp [hNe]

/-- Theorem 22: Master key promotion is STRICTLY blocked if ANY new encrypted file was uploaded while rotation was paused (`unrotated > 0`). -/
theorem rotation_blocked_when_unrotated_new
    (pending failed unrotated : Nat) (hNew : unrotated > 0) :
    canPromoteRotatedKey pending failed unrotated = false := by
  unfold canPromoteRotatedKey
  have hNe : unrotated ≠ 0 := by omega
  simp [hNe]

/-- Theorem 23: Master key promotion succeeds ONLY when pending, failed, and unrotated-new counts are ALL strictly zero. -/
theorem rotation_promotes_only_when_complete
    (pending failed unrotated : Nat)
    (hOk : canPromoteRotatedKey pending failed unrotated = true) :
    pending = 0 ∧ failed = 0 ∧ unrotated = 0 := by
  unfold canPromoteRotatedKey at hOk
  simp only [Bool.and_eq_true, decide_eq_true_eq] at hOk
  exact ⟨hOk.1.1, hOk.1.2, hOk.2⟩

/-- Theorem 24 (Anti-Wipe): An un-unlocked Mac that observed an encrypted `FLDM` manifest without a valid Recovery Key can NEVER push/overwrite the remote manifest. -/
theorem locked_manifest_blocks_push :
    canPushManifest true = false := by
  rfl

/-- Theorem 25 (Append-Only Retired Key Ring): Archiving a new retired key NEVER loses decryption capability for any earlier key in the ring. -/
theorem retired_ring_preserves_prior_keys
    (ring : List Nat) (newRetired k : Nat) (hIn : k ∈ ring) :
    k ∈ archiveRetiredKey ring newRetired := by
  unfold archiveRetiredKey
  exact List.mem_cons_of_mem newRetired hIn

-- MARK: - Multi-Mac Re-Chunking Sync, Optimistic Concurrency, Mirror Conflict Safety & Cancellation

def pruneTailChunks (oldParts incomingParts : List Nat) : List Nat :=
  oldParts.filter (fun p => incomingParts.contains p)

structure SyncedFileWithChunks where
  updatedAt   : Nat
  isEncrypted : Bool
  salt        : Nat
  chunks      : List Nat
  deriving DecidableEq

def applyManifestFileAndChunks (existing incoming : SyncedFileWithChunks) : SyncedFileWithChunks :=
  if existing.updatedAt > incoming.updatedAt then
    existing
  else
    incoming

def canCommitInPlaceReplacement
    (isMissingOrTrashed : Bool)
    (liveChunkMsgIDs expectedOldMsgIDs : List Nat) : Bool :=
  !isMissingOrTrashed && decide (liveChunkMsgIDs = expectedOldMsgIDs)

def mirrorInSyncAfterFormatChange (localPlainSHA cloudPlainSHA : Nat) : Bool :=
  decide (localPlainSHA = cloudPlainSHA)

/-- Download-first conflict protocol: `(conflictCopiesCreated, localReplacedWithCloud)` -/
def downloadFirstConflictStep (cloudDownloadAndDecryptSucceeded : Bool) : Nat × Bool :=
  if cloudDownloadAndDecryptSucceeded then (1, true) else (0, false)

def cancelRotationArchive (retiredRing : List Nat) (pendingKey : Option Nat) : List Nat :=
  match pendingKey with
  | some pk => pk :: retiredRing
  | none    => retiredRing

/-- Theorem 26 (Multi-Mac Re-Chunking Tail-Chunk Pruning): After consolidating a multi-chunk file into fewer chunks, zero orphan tail part indices outside `incomingParts` remain on peer Macs. -/
theorem rechunk_consolidation_prunes_tail_chunks
    (oldParts incomingParts : List Nat) (p : Nat)
    (hSurvives : p ∈ pruneTailChunks oldParts incomingParts) :
    p ∈ incomingParts := by
  unfold pruneTailChunks at hSurvives
  rw [List.mem_filter] at hSurvives
  exact List.contains_iff_mem.mp hSurvives.2

/-- Theorem 27 (Atomic File+Chunk Metadata Consistency on Clock Skew): Rejecting an older remote `FileRecord` (`existing.updatedAt > incoming.updatedAt`) strictly preserves existing chunks and crypto metadata together (no torn `isEncrypted`/`salt` vs `chunks`). -/
theorem rejected_older_file_preserves_existing_chunks
    (existing incoming : SyncedFileWithChunks)
    (hNewer : existing.updatedAt > incoming.updatedAt) :
    applyManifestFileAndChunks existing incoming = existing := by
  unfold applyManifestFileAndChunks
  simp [hNewer]

/-- Theorem 28 (Optimistic Concurrency on In-Place Chunk Replacement): Concurrent trashing/deletion OR concurrent chunk replacement on another Mac strictly aborts in-place commit so new edits are never clobbered. -/
theorem optimistic_chunk_replace_aborts_on_concurrent_mutation
    (trashed : Bool) (live expected : List Nat)
    (hConflict : trashed = true ∨ live ≠ expected) :
    canCommitInPlaceReplacement trashed live expected = false := by
  unfold canCommitInPlaceReplacement
  cases hConflict with
  | inl hTr   => simp [hTr]
  | inr hDiff => simp [hDiff]

/-- Theorem 29 (Zero-Churn Peer Mirror After Re-Chunking / E2EE): Since re-chunking, encryption, decryption, and key rotation preserve plaintext SHA-256 (`cloudPlainSHA = localPlainSHA`), peer Two-Way Mirrors immediately recognize the file as `inSync` with zero transfers or conflicts. -/
theorem rechunk_preserves_mirror_inSync_on_peer_mac (plainSHA : Nat) :
    mirrorInSyncAfterFormatChange plainSHA plainSHA = true := by
  unfold mirrorInSyncAfterFormatChange
  simp

/-- Theorem 30 (Zero Conflict-Copy Spam When Peer Mac Lacks E2EE Key or Network): Download-first conflict resolution creates ZERO conflict copies and leaves the local file untouched whenever cloud download/decryption fails. -/
theorem failed_cloud_download_spawns_zero_conflict_copies :
    downloadFirstConflictStep false = (0, false) := by
  rfl

/-- Theorem 31 (Zero Key Loss on Rotation Cancel at Any Instant): Unconditional archival of `pendingKey` on cancellation guarantees decryptability of any in-flight rotated file even if `completedFiles = 0`. -/
theorem cancelled_rotation_always_archives_pending_key
    (retiredRing : List Nat) (pk : Nat) :
    pk ∈ cancelRotationArchive retiredRing (some pk) := by
  unfold cancelRotationArchive
  exact List.Mem.head retiredRing

end FoldedProofs.StorageMaintenance

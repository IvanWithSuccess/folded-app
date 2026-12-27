/-!
# Formal Proofs for Backward-Compatible Manifest v1 -> v2 Migration

Corresponds to:
- `Packages/FoldedCore/Sources/FoldedCore/Sync/ManifestCodec.swift`
  (`ManifestMigrator.convertMTProtoMessageIDToTDLib`,
   `ManifestMigrator.convertV1ChatIDToTDLib`,
   `ManifestMigrator.migrateV1ToV2`)

We formally prove:
1. `mtprotoToTDLib_injective`: Distinct positive 32-bit MTProto server message IDs
   (from legacy Rust/`grammers` v1 manifests) NEVER collide after TDLib `id << 20` conversion.
2. `mtprotoToTDLib_aligned_and_roundtrip`: Every converted TDLib message ID is strictly
   positive, aligned to `2^20` (`tdlibID % 2^20 = 0`), and `tdlibID / 2^20 = mtprotoID`.
3. `v1ChatID_channel_injective`: Distinct positive MTProto channel IDs map injectively to
   TDLib supergroup IDs (`-10^12 - id`) and NEVER collide with any positive Saved Messages
   user chat ID.
4. `reindexedChunks_consecutive`: Re-indexing filtered & sorted v1 chunks produces strictly
   consecutive `partIndex` (`0, 1, ..., n-1`) so `StreamChunker.reassemble` never fails with
   `missingChunk`.
5. `migrateV1File_invariants`: Every migrated v1 file preserves unencrypted compatibility
   (`isEncrypted = false`), guarantees `versionNumber ≥ 1`, and guarantees `chunkSize > 0`.
-/

namespace FoldedProofs.ManifestMigration

def tdlibShiftFactor : Nat := 1048576 -- 2^20
def maxMTProtoMsgID  : Nat := 2147483647 -- Int32.max
def supergroupOffset : Int := 1000000000000 -- 10^12

/-- Model of `ManifestMigrator.convertMTProtoMessageIDToTDLib` on positive 32-bit MTProto IDs. -/
def mtprotoToTDLib (mtprotoID : Nat) : Nat :=
  if mtprotoID = 0 then 0
  else if mtprotoID ≤ maxMTProtoMsgID then mtprotoID * tdlibShiftFactor
  else mtprotoID

/-- Theorem 1: MTProto -> TDLib message ID mapping is strictly injective on all valid
    32-bit MTProto message IDs (`1 .. Int32.max`) — two legacy chunks can NEVER collide! -/
theorem mtprotoToTDLib_injective
    (a b : Nat)
    (haPos : 0 < a) (haMax : a ≤ maxMTProtoMsgID)
    (hbPos : 0 < b) (hbMax : b ≤ maxMTProtoMsgID)
    (hEq : mtprotoToTDLib a = mtprotoToTDLib b) :
    a = b := by
  unfold mtprotoToTDLib tdlibShiftFactor at hEq
  have ha0 : a ≠ 0 := Nat.ne_of_gt haPos
  have hb0 : b ≠ 0 := Nat.ne_of_gt hbPos
  simp only [ha0, hb0, haMax, hbMax, ↓reduceIte] at hEq
  omega

/-- Theorem 2: Every converted v1 message ID is aligned to `2^20`, strictly positive,
    and dividing by `2^20` recovers the exact original MTProto message ID. -/
theorem mtprotoToTDLib_aligned_and_roundtrip
    (m : Nat) (hmPos : 0 < m) (hmMax : m ≤ maxMTProtoMsgID) :
    tdlibShiftFactor ≤ mtprotoToTDLib m ∧
    mtprotoToTDLib m % tdlibShiftFactor = 0 ∧
    mtprotoToTDLib m / tdlibShiftFactor = m := by
  unfold mtprotoToTDLib
  have hm0 : m ≠ 0 := Nat.ne_of_gt hmPos
  simp only [hm0, hmMax, ↓reduceIte]
  have hShiftPos : 0 < tdlibShiftFactor := by decide
  refine ⟨?_, ?_, ?_⟩
  · have := Nat.mul_le_mul_right tdlibShiftFactor hmPos
    simpa using this
  · exact Nat.mul_mod_left m tdlibShiftFactor
  · exact Nat.mul_div_cancel m hShiftPos

/-- Model of `ManifestMigrator.convertV1ChatIDToTDLib`. -/
def convertV1ChatID (storageHubID : Option Int) (savedMessagesChatID : Int) : Int :=
  match storageHubID with
  | none => savedMessagesChatID
  | some hubID =>
      if hubID = 0 then savedMessagesChatID
      else if hubID < 0 then hubID
      else -supergroupOffset - hubID

/-- Theorem 3a: Distinct positive MTProto channel IDs map injectively to negative TDLib chat IDs. -/
theorem v1ChatID_channel_injective
    (c1 c2 savedChat : Int) (hc1 : 0 < c1) (hc2 : 0 < c2)
    (hEq : convertV1ChatID (some c1) savedChat = convertV1ChatID (some c2) savedChat) :
    c1 = c2 := by
  unfold convertV1ChatID supergroupOffset at hEq
  have h1ne : c1 ≠ 0 := by omega
  have h2ne : c2 ≠ 0 := by omega
  have h1nlt : ¬(c1 < 0) := by omega
  have h2nlt : ¬(c2 < 0) := by omega
  simp only [h1ne, h2ne, h1nlt, h2nlt, ↓reduceIte] at hEq
  omega

/-- Theorem 3b: A converted channel chat ID is strictly negative (`< -10^12`), so it can
    NEVER collide with a positive Saved Messages user chat ID. -/
theorem v1ChatID_channel_disjoint_from_saved_messages
    (channelID savedChat : Int) (hc : 0 < channelID) (hs : 0 < savedChat) :
    convertV1ChatID (some channelID) savedChat ≠ savedChat := by
  unfold convertV1ChatID supergroupOffset
  have hne : channelID ≠ 0 := by omega
  have hnlt : ¬(channelID < 0) := by omega
  simp only [hne, hnlt, ↓reduceIte]
  omega

/-- Re-indexing normalized v1 chunks starting from `startIdx` (`0, 1, ..., n-1`). -/
def reindexChunks (startIdx : Nat) : List Nat → List (Nat × Nat)
  | [] => []
  | msgID :: rest => (startIdx, msgID) :: reindexChunks (startIdx + 1) rest

def HasConsecutiveIndices (expected : Nat) : List (Nat × Nat) → Prop
  | [] => True
  | (idx, _) :: rest => idx = expected ∧ HasConsecutiveIndices (expected + 1) rest

/-- Theorem 4: Re-indexed migrated v1 chunks ALWAYS have strictly consecutive `partIndex`
    starting from 0 (guaranteeing `StreamChunker.reassemble` succeeds without `missingChunk`). -/
theorem reindexChunks_consecutive (startIdx : Nat) (msgs : List Nat) :
    HasConsecutiveIndices startIdx (reindexChunks startIdx msgs) := by
  induction msgs generalizing startIdx with
  | nil => simp [reindexChunks, HasConsecutiveIndices]
  | cons _ rest ih =>
    simp only [reindexChunks, HasConsecutiveIndices, true_and]
    exact ih (startIdx + 1)

/-- Model of v1 -> v2 file metadata invariants. -/
structure MigratedFileMeta where
  isEncrypted   : Bool
  versionNumber : Nat
  chunkSize     : Nat

def standardFallbackChunkSize : Nat := 1900000000

def migrateFileMeta (v1ChunkSize v1TotalSize v1VersionNumber : Nat) : MigratedFileMeta :=
  { isEncrypted   := false
    versionNumber := max 1 v1VersionNumber
    chunkSize     := if v1ChunkSize > 0 then v1ChunkSize else max v1TotalSize standardFallbackChunkSize }

/-- Theorem 5: Every migrated v1 file is plaintext-compatible (`isEncrypted = false`),
    has `versionNumber ≥ 1`, and has strictly positive `chunkSize`. -/
theorem migrateFileMeta_invariants (cs ts ver : Nat) :
    let m := migrateFileMeta cs ts ver
    m.isEncrypted = false ∧ 1 ≤ m.versionNumber ∧ 0 < m.chunkSize := by
  dsimp only [migrateFileMeta, standardFallbackChunkSize]
  refine ⟨rfl, by omega, ?_⟩
  split <;> omega

end FoldedProofs.ManifestMigration


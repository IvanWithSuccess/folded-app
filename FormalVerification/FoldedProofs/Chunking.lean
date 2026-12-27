/-!
# Formal Proofs for `StreamChunker` & `ChunkConstants`

Corresponds to:
- `Packages/FoldedCore/Sources/FoldedCore/Storage/StreamChunker.swift`

We formally prove:
1. `maxChunkSize_pos` & `maxChunkSize_le_cap`: Effective chunk cap is strictly positive
   and never exceeds Telegram's tier limit (1.9 GB Standard / 3.9 GB Premium).
2. `planChunks_nonempty`: Every file (including 0-byte files) yields at least 1 chunk.
3. `planChunks_sum_eq_totalSize`: Exact byte conservation — the sum of all planned
   chunk sizes equals `totalSize`.
4. `planChunks_size_le_max`: No planned chunk ever exceeds `effectiveMax`.
5. `planChunks_contiguous`: Every chunk starts at the exact cumulative byte offset
   of all preceding chunks (zero gaps, zero overlaps).
6. `planChunks_indices_consecutive`: `partIndex` values are strictly `0, 1, ..., n - 1`
   (guaranteeing `StreamChunker.reassemble` succeeds without `missingChunk`).
-/

namespace FoldedProofs.Chunking

def standardMaxChunkBytes : Nat := 1900000000
def premiumMaxChunkBytes  : Nat := 3900000000
def minCustomChunkBytes   : Nat := 50000001

/-- Model of `ChunkConstants.maxChunkSize(isPremium:customLimitGB:)`. -/
def maxChunkSize (isPremium : Bool) (customBytes : Option Nat) : Nat :=
  let cap := if isPremium then premiumMaxChunkBytes else standardMaxChunkBytes
  match customBytes with
  | some c => if c ≥ minCustomChunkBytes then min c cap else cap
  | none   => cap

theorem maxChunkSize_pos (isPremium : Bool) (customBytes : Option Nat) :
    0 < maxChunkSize isPremium customBytes := by
  unfold maxChunkSize standardMaxChunkBytes premiumMaxChunkBytes minCustomChunkBytes
  cases isPremium <;> cases customBytes <;> simp <;> split <;> omega

theorem maxChunkSize_le_cap (isPremium : Bool) (customBytes : Option Nat) :
    maxChunkSize isPremium customBytes ≤
      (if isPremium then premiumMaxChunkBytes else standardMaxChunkBytes) := by
  unfold maxChunkSize
  cases customBytes with
  | none => simp
  | some c =>
    simp only []
    split <;> omega

/-- Model of `ChunkPlanItem` from `StreamChunker.swift`. -/
structure ChunkPlanItem where
  partIndex   : Nat
  plainOffset : Nat
  plainSize   : Nat
  deriving DecidableEq, Repr

/-- Tail-recursive worker matching `StreamChunker.planChunks(totalSize:maxChunkSize:)`. -/
def planChunksAux (remaining offset idx effectiveMax : Nat) (hMax : 0 < effectiveMax) :
    List ChunkPlanItem :=
  if h : remaining = 0 then
    []
  else
    let len := min effectiveMax remaining
    have hPos : 0 < len := Nat.lt_min.mpr ⟨hMax, Nat.pos_of_ne_zero h⟩
    have hDec : remaining - len < remaining := Nat.sub_lt (Nat.pos_of_ne_zero h) hPos
    { partIndex := idx, plainOffset := offset, plainSize := len } ::
      planChunksAux (remaining - len) (offset + len) (idx + 1) effectiveMax hMax
termination_by remaining

/-- Exact model of `StreamChunker.planChunks`. -/
def planChunks (totalSize rawMaxChunkSize : Nat) : List ChunkPlanItem :=
  let effectiveMax := max 1 rawMaxChunkSize
  if totalSize = 0 then
    [{ partIndex := 0, plainOffset := 0, plainSize := 0 }]
  else
    planChunksAux totalSize 0 0 effectiveMax (by omega)

def totalPlannedBytes (items : List ChunkPlanItem) : Nat :=
  items.foldr (fun item acc => item.plainSize + acc) 0

/-- Helper lemma: byte conservation of `planChunksAux`. -/
theorem planChunksAux_sum (remaining offset idx effectiveMax : Nat) (hMax : 0 < effectiveMax) :
    totalPlannedBytes (planChunksAux remaining offset idx effectiveMax hMax) = remaining := by
  unfold planChunksAux
  by_cases h : remaining = 0
  · simp [h, totalPlannedBytes]
  · simp only [h, ↓reduceDIte, totalPlannedBytes, List.foldr_cons]
    have hPos : 0 < min effectiveMax remaining := Nat.lt_min.mpr ⟨hMax, Nat.pos_of_ne_zero h⟩
    have hDec : remaining - min effectiveMax remaining < remaining := Nat.sub_lt (Nat.pos_of_ne_zero h) hPos
    have hRec := planChunksAux_sum (remaining - min effectiveMax remaining) (offset + min effectiveMax remaining) (idx + 1) effectiveMax hMax
    unfold totalPlannedBytes at hRec
    rw [hRec]
    omega
termination_by remaining

/-- Theorem 1: Byte conservation — chunk sizes always sum to exact `totalSize`. -/
theorem planChunks_sum_eq_totalSize (totalSize rawMax : Nat) :
    totalPlannedBytes (planChunks totalSize rawMax) = totalSize := by
  unfold planChunks
  dsimp only
  split
  · next h0 => simp [totalPlannedBytes, h0]
  · exact planChunksAux_sum totalSize 0 0 (max 1 rawMax) (by omega)

/-- Theorem 2: Non-emptiness — even a 0-byte file produces at least 1 chunk. -/
theorem planChunks_nonempty (totalSize rawMax : Nat) :
    (planChunks totalSize rawMax).length ≥ 1 := by
  unfold planChunks
  dsimp only
  split
  · simp
  · next hne =>
    unfold planChunksAux
    simp [hne]

/-- Helper lemma: every item produced by `planChunksAux` respects `plainSize ≤ effectiveMax`. -/
theorem planChunksAux_size_le (remaining offset idx effectiveMax : Nat) (hMax : 0 < effectiveMax) :
    ∀ item ∈ planChunksAux remaining offset idx effectiveMax hMax, item.plainSize ≤ effectiveMax := by
  intro item hMem
  unfold planChunksAux at hMem
  by_cases h : remaining = 0
  · simp [h] at hMem
  · simp only [h, ↓reduceDIte, List.mem_cons] at hMem
    rcases hMem with rfl | hTail
    · exact Nat.min_le_left effectiveMax remaining
    · have hPos : 0 < min effectiveMax remaining := Nat.lt_min.mpr ⟨hMax, Nat.pos_of_ne_zero h⟩
      have hDec : remaining - min effectiveMax remaining < remaining := Nat.sub_lt (Nat.pos_of_ne_zero h) hPos
      exact planChunksAux_size_le (remaining - min effectiveMax remaining) (offset + min effectiveMax remaining) (idx + 1) effectiveMax hMax item hTail
termination_by remaining

/-- Theorem 3: Telegram size bound — no planned chunk ever exceeds `max 1 rawMax`. -/
theorem planChunks_size_le_max (totalSize rawMax : Nat) :
    ∀ item ∈ planChunks totalSize rawMax, item.plainSize ≤ max 1 rawMax := by
  unfold planChunks
  dsimp only
  split
  · intro item hMem
    simp only [List.mem_singleton] at hMem
    subst hMem
    simp
  · exact planChunksAux_size_le totalSize 0 0 (max 1 rawMax) (by omega)

/-- Inductive predicate stating that chunks are contiguous starting at `expectedOffset`
    with consecutive `partIndex` starting at `expectedIdx`. -/
def ContiguousAndIndexed (expectedOffset expectedIdx : Nat) : List ChunkPlanItem → Prop
  | [] => True
  | item :: rest =>
      item.plainOffset = expectedOffset ∧
      item.partIndex = expectedIdx ∧
      ContiguousAndIndexed (expectedOffset + item.plainSize) (expectedIdx + 1) rest

theorem planChunksAux_contiguous (remaining offset idx effectiveMax : Nat) (hMax : 0 < effectiveMax) :
    ContiguousAndIndexed offset idx (planChunksAux remaining offset idx effectiveMax hMax) := by
  unfold planChunksAux
  by_cases h : remaining = 0
  · simp [h, ContiguousAndIndexed]
  · simp only [h, ↓reduceDIte, ContiguousAndIndexed, true_and]
    have hPos : 0 < min effectiveMax remaining := Nat.lt_min.mpr ⟨hMax, Nat.pos_of_ne_zero h⟩
    have hDec : remaining - min effectiveMax remaining < remaining := Nat.sub_lt (Nat.pos_of_ne_zero h) hPos
    exact planChunksAux_contiguous (remaining - min effectiveMax remaining) (offset + min effectiveMax remaining) (idx + 1) effectiveMax hMax
termination_by remaining

/-- Theorem 4: Zero gaps, zero overlaps, strictly consecutive `partIndex` starting from 0. -/
theorem planChunks_contiguous_and_indexed (totalSize rawMax : Nat) :
    ContiguousAndIndexed 0 0 (planChunks totalSize rawMax) := by
  unfold planChunks
  dsimp only
  split
  · simp [ContiguousAndIndexed]
  · exact planChunksAux_contiguous totalSize 0 0 (max 1 rawMax) (by omega)

end FoldedProofs.Chunking

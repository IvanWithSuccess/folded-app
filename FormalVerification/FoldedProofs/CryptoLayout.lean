/-!
# Formal Proofs for `CryptoEngine` FLDE Binary Layout, Nonce Uniqueness & Range Mapping

Corresponds to:
- `Packages/FoldedCore/Sources/FoldedCore/Crypto/CryptoEngine.swift`

We formally prove:
1. `nonce_injective`: Deterministic 96-bit AES-GCM nonces `[partIndex: UInt32][blockIndex: UInt64]`
   are strictly injective — guaranteeing AES-256-GCM NEVER reuses a nonce for distinct blocks/parts.
2. `blockCount_bounds`: `blockCount = (plainLength + blockSize - 1) / blockSize` covers exact
   plaintext length with zero wasted empty trailing blocks.
3. `encryptedOffset_contiguous`: Every block `k + 1` starts immediately after block `k`'s
   ciphertext + 16-byte GCM authentication tag (zero gaps, zero overlaps).
4. `lastBlock_end_eq_totalEncryptedSize`: The byte offset at the end of the final encrypted block
   equals `headerSize + plainLength + gcmTagSize * blockCount`.
5. `range_mapping_sound`: For EVERY valid non-empty plaintext range `[lo, hi) ⊆ [0, plainLength)`:
   - `firstBlock ≤ lastBlock < blockCount`
   - The mapped encrypted byte slice stays strictly within `[64, totalEncryptedSize]` (never reads past EOF)
   - `leadingTrim + (hi - lo)` fits strictly within the decrypted plaintext of `[firstBlock..lastBlock]`
   - The decrypted offset `firstBlock * blockSize + leadingTrim` equals `lo` (exact byte alignment!).
-/

namespace FoldedProofs.CryptoLayout

def headerSize : Nat := 64
def gcmTagSize : Nat := 16
def minBlockSize : Nat := 4096
def maxBlockSize : Nat := 64 * 1024 * 1024

/-- Model of `CryptoEngine.makeNonce(partIndex:blockIndex:)` as a 96-bit integer:
    `partIndex * 2^64 + blockIndex` where `blockIndex < 2^64`. -/
def makeNonceInt (partIndex blockIndex : Nat) : Nat :=
  partIndex * (2 ^ 64) + blockIndex

/-- Theorem 1 (Cryptographic Safety): AES-GCM nonce construction is strictly injective
    over all `(UInt32, UInt64)` pairs — nonce reuse is mathematically impossible. -/
theorem nonce_injective
    (p1 p2 b1 b2 : Nat)
    (hb1 : b1 < 2 ^ 64)
    (hb2 : b2 < 2 ^ 64)
    (hEq : makeNonceInt p1 b1 = makeNonceInt p2 b2) :
    p1 = p2 ∧ b1 = b2 := by
  unfold makeNonceInt at hEq
  omega

/-- Validated `EncryptedChunkHeader` matching `EncryptedChunkHeader.init`. -/
structure ValidHeader where
  blockSize   : Nat
  plainLength : Nat
  hMin        : minBlockSize ≤ blockSize
  hMax        : blockSize ≤ maxBlockSize

theorem ValidHeader.blockSize_pos (h : ValidHeader) : 0 < h.blockSize := by
  have := h.hMin
  unfold minBlockSize at this
  omega

/-- Model of `EncryptedChunkHeader.blockCount`. -/
def ValidHeader.blockCount (h : ValidHeader) : Nat :=
  if h.plainLength = 0 then 0 else (h.plainLength + h.blockSize - 1) / h.blockSize

/-- Model of `EncryptedChunkHeader.plaintextBlockSize(at:)`. -/
def ValidHeader.plaintextBlockSize (h : ValidHeader) (blockIndex : Nat) : Nat :=
  let start := blockIndex * h.blockSize
  let remaining := h.plainLength - start
  min h.blockSize remaining

/-- Model of `EncryptedChunkHeader.encryptedBlockSize(at:)`. -/
def ValidHeader.encryptedBlockSize (h : ValidHeader) (blockIndex : Nat) : Nat :=
  h.plaintextBlockSize blockIndex + gcmTagSize

/-- Model of `EncryptedChunkHeader.encryptedOffset(forBlock:)`. -/
def ValidHeader.encryptedOffset (h : ValidHeader) (blockIndex : Nat) : Nat :=
  headerSize + blockIndex * (h.blockSize + gcmTagSize)

/-- Model of `EncryptedChunkHeader.totalEncryptedSize`. -/
def ValidHeader.totalEncryptedSize (h : ValidHeader) : Nat :=
  headerSize + h.plainLength + h.blockCount * gcmTagSize

/-- Lemma: For every non-final block `k` with `(k + 1) * blockSize ≤ plainLength`,
    its plaintext size is full `blockSize`. -/
theorem full_block_plaintext_size (h : ValidHeader) (k : Nat)
    (hk : (k + 1) * h.blockSize ≤ h.plainLength) :
    h.plaintextBlockSize k = h.blockSize := by
  dsimp only [ValidHeader.plaintextBlockSize]
  have h1 : k * h.blockSize + h.blockSize ≤ h.plainLength := by
    simpa [Nat.add_mul, Nat.one_mul] using hk
  omega

/-- Lemma: `blockCount` arithmetic characterization for positive `plainLength`. -/
theorem blockCount_pos_bounds (h : ValidHeader) (hPos : 0 < h.plainLength) :
    0 < h.blockCount ∧
    (h.blockCount - 1) * h.blockSize < h.plainLength ∧
    h.plainLength ≤ h.blockCount * h.blockSize := by
  have hbs := h.blockSize_pos
  have hne : h.plainLength ≠ 0 := Nat.ne_of_gt hPos
  have hDef : h.blockCount = (h.plainLength + h.blockSize - 1) / h.blockSize := by
    simp [ValidHeader.blockCount, hne]
  rw [hDef]
  have hMod := Nat.div_add_mod (h.plainLength + h.blockSize - 1) h.blockSize
  have hModLt := Nat.mod_lt (h.plainLength + h.blockSize - 1) hbs
  have hqPos : 0 < (h.plainLength + h.blockSize - 1) / h.blockSize := Nat.div_pos (by omega) hbs
  generalize (h.plainLength + h.blockSize - 1) / h.blockSize = q at hMod hqPos ⊢
  have h1 : q * h.blockSize ≤ h.plainLength + h.blockSize - 1 := by
    have : h.blockSize * q ≤ h.plainLength + h.blockSize - 1 := by omega
    simpa [Nat.mul_comm] using this
  have h2 : h.plainLength + h.blockSize - 1 < q * h.blockSize + h.blockSize := by
    have : h.plainLength + h.blockSize - 1 < h.blockSize * q + h.blockSize := by omega
    simpa [Nat.mul_comm] using this
  have hSub : (q - 1) * h.blockSize + h.blockSize = q * h.blockSize := by
    calc (q - 1) * h.blockSize + h.blockSize
        = (q - 1 + 1) * h.blockSize := by rw [Nat.add_mul, Nat.one_mul]
      _ = q * h.blockSize := by rw [Nat.sub_add_cancel hqPos]
  refine ⟨hqPos, ?_, ?_⟩ <;> omega

/-- Theorem 2: Non-final blocks are contiguous in the encrypted file:
    `encryptedOffset(k) + encryptedBlockSize(k) = encryptedOffset(k + 1)`. -/
theorem encryptedOffset_contiguous (h : ValidHeader) (k : Nat)
    (hk : k + 1 < h.blockCount) :
    h.encryptedOffset k + h.encryptedBlockSize k = h.encryptedOffset (k + 1) := by
  have hPos : 0 < h.plainLength := by
    by_cases hz : h.plainLength = 0
    · simp [ValidHeader.blockCount, hz] at hk
    · omega
  obtain ⟨_, hPrevLt, _⟩ := blockCount_pos_bounds h hPos
  have hkLe : k + 1 ≤ h.blockCount - 1 := by omega
  have hMulLe : (k + 1) * h.blockSize ≤ (h.blockCount - 1) * h.blockSize :=
    Nat.mul_le_mul_right h.blockSize hkLe
  have hFull : h.plaintextBlockSize k = h.blockSize :=
    full_block_plaintext_size h k (Nat.le_of_lt (Nat.lt_of_le_of_lt hMulLe hPrevLt))
  unfold ValidHeader.encryptedOffset ValidHeader.encryptedBlockSize
  rw [hFull]
  have hDist : (k + 1) * (h.blockSize + gcmTagSize) = k * (h.blockSize + gcmTagSize) + (h.blockSize + gcmTagSize) := by
    rw [Nat.add_mul, Nat.one_mul]
  omega

/-- Theorem 3: End of the last encrypted block equals `totalEncryptedSize` exactly. -/
theorem lastBlock_end_eq_totalEncryptedSize (h : ValidHeader) (hPos : 0 < h.plainLength) :
    h.encryptedOffset (h.blockCount - 1) + h.encryptedBlockSize (h.blockCount - 1) =
      h.totalEncryptedSize := by
  obtain ⟨hbcPos, hPrevLt, hLe⟩ := blockCount_pos_bounds h hPos
  have hLastPlain : h.plaintextBlockSize (h.blockCount - 1) =
      h.plainLength - (h.blockCount - 1) * h.blockSize := by
    dsimp only [ValidHeader.plaintextBlockSize]
    have hSub : (h.blockCount - 1) * h.blockSize + h.blockSize = h.blockCount * h.blockSize := by
      calc (h.blockCount - 1) * h.blockSize + h.blockSize
          = (h.blockCount - 1 + 1) * h.blockSize := by rw [Nat.add_mul, Nat.one_mul]
        _ = h.blockCount * h.blockSize := by rw [Nat.sub_add_cancel hbcPos]
    omega
  unfold ValidHeader.encryptedOffset ValidHeader.encryptedBlockSize ValidHeader.totalEncryptedSize
  rw [hLastPlain]
  have hMulAdd : (h.blockCount - 1) * (h.blockSize + gcmTagSize) =
      (h.blockCount - 1) * h.blockSize + (h.blockCount - 1) * gcmTagSize :=
    Nat.mul_add (h.blockCount - 1) h.blockSize gcmTagSize
  have hTagAdd : (h.blockCount - 1) * gcmTagSize + gcmTagSize = h.blockCount * gcmTagSize := by
    calc (h.blockCount - 1) * gcmTagSize + gcmTagSize
        = (h.blockCount - 1 + 1) * gcmTagSize := by rw [Nat.add_mul, Nat.one_mul]
      _ = h.blockCount * gcmTagSize := by rw [Nat.sub_add_cancel hbcPos]
  omega

/-- Model of `CryptoEngine.mapPlainRangeToEncrypted(plainRange:header:)`. -/
structure RangeMapping where
  firstBlockIndex      : Nat
  lastBlockIndex       : Nat
  encryptedOffset      : Nat
  encryptedLength      : Nat
  leadingTrimBytes     : Nat
  requestedPlainLength : Nat

def mapPlainRange (lo hi : Nat) (h : ValidHeader) : RangeMapping :=
  let firstBlock := lo / h.blockSize
  let lastBlock := (hi - 1) / h.blockSize
  let startOff := h.encryptedOffset firstBlock
  let endOff := h.encryptedOffset lastBlock + h.encryptedBlockSize lastBlock
  { firstBlockIndex      := firstBlock
    lastBlockIndex       := lastBlock
    encryptedOffset      := startOff
    encryptedLength      := endOff - startOff
    leadingTrimBytes     := lo - firstBlock * h.blockSize
    requestedPlainLength := hi - lo }

/-- Helper: end offset of any valid block `k < blockCount` never exceeds `totalEncryptedSize`. -/
theorem block_end_le_totalEncryptedSize (h : ValidHeader) (k : Nat) (hk : k < h.blockCount) :
    h.encryptedOffset k + h.encryptedBlockSize k ≤ h.totalEncryptedSize := by
  have hPos : 0 < h.plainLength := by
    by_cases hz : h.plainLength = 0
    · simp [ValidHeader.blockCount, hz] at hk
    · omega
  by_cases hLast : k = h.blockCount - 1
  · subst hLast
    exact Nat.le_of_eq (lastBlock_end_eq_totalEncryptedSize h hPos)
  · have hkLtLast : k + 1 < h.blockCount := by omega
    have hNext := encryptedOffset_contiguous h k hkLtLast
    rw [hNext]
    -- Show encryptedOffset (k + 1) ≤ encryptedOffset (blockCount - 1) + encryptedBlockSize (blockCount - 1)
    have hLeLast : k + 1 ≤ h.blockCount - 1 := by omega
    have hOffLe : h.encryptedOffset (k + 1) ≤ h.encryptedOffset (h.blockCount - 1) := by
      unfold ValidHeader.encryptedOffset
      have := Nat.mul_le_mul_right (h.blockSize + gcmTagSize) hLeLast
      omega
    have hTotal := lastBlock_end_eq_totalEncryptedSize h hPos
    omega

/-- Theorem 4 (End-to-End Random-Access Soundness):
    For EVERY valid non-empty plaintext range `[lo, hi) ⊆ [0, plainLength)`:
    1. `firstBlockIndex ≤ lastBlockIndex < blockCount`
    2. `encryptedOffset + encryptedLength ≤ totalEncryptedSize` (never reads past EOF)
    3. `firstBlockIndex * blockSize + leadingTrimBytes = lo` (exact byte start alignment)
    4. `hi ≤ min plainLength ((lastBlockIndex + 1) * blockSize)` (exact byte coverage). -/
theorem range_mapping_sound (h : ValidHeader) (lo hi : Nat)
    (hNonEmpty : lo < hi) (hInBounds : hi ≤ h.plainLength) :
    let m := mapPlainRange lo hi h
    m.firstBlockIndex ≤ m.lastBlockIndex ∧
    m.lastBlockIndex < h.blockCount ∧
    m.encryptedOffset + m.encryptedLength ≤ h.totalEncryptedSize ∧
    m.firstBlockIndex * h.blockSize + m.leadingTrimBytes = lo ∧
    m.leadingTrimBytes < h.blockSize ∧
    hi ≤ (m.lastBlockIndex + 1) * h.blockSize := by
  have hbs := h.blockSize_pos
  have hPos : 0 < h.plainLength := by omega
  obtain ⟨hbcPos, _, hLe⟩ := blockCount_pos_bounds h hPos
  dsimp only [mapPlainRange]
  have hFirstLeLast : lo / h.blockSize ≤ (hi - 1) / h.blockSize :=
    Nat.div_le_div_right (by omega)
  have hLastLtCount : (hi - 1) / h.blockSize < h.blockCount := by
    have h1 : hi - 1 < h.blockCount * h.blockSize := by omega
    have h2 : (hi - 1) / h.blockSize < h.blockCount := (Nat.div_lt_iff_lt_mul hbs).mpr h1
    exact h2
  have hStartLeEnd :
      h.encryptedOffset (lo / h.blockSize) ≤
      h.encryptedOffset ((hi - 1) / h.blockSize) + h.encryptedBlockSize ((hi - 1) / h.blockSize) := by
    unfold ValidHeader.encryptedOffset ValidHeader.encryptedBlockSize
    have := Nat.mul_le_mul_right (h.blockSize + gcmTagSize) hFirstLeLast
    omega
  have hEndLeTotal := block_end_le_totalEncryptedSize h ((hi - 1) / h.blockSize) hLastLtCount
  have hLoDivMod : h.blockSize * (lo / h.blockSize) + lo % h.blockSize = lo :=
    Nat.div_add_mod lo h.blockSize
  have hLoMulLe : (lo / h.blockSize) * h.blockSize ≤ lo := by
    have : h.blockSize * (lo / h.blockSize) ≤ lo := by omega
    simpa [Nat.mul_comm] using this
  have hLoModLt : lo % h.blockSize < h.blockSize := Nat.mod_lt lo hbs
  have hHiDivMod : h.blockSize * ((hi - 1) / h.blockSize) + (hi - 1) % h.blockSize = hi - 1 :=
    Nat.div_add_mod (hi - 1) h.blockSize
  have hHiModLt : (hi - 1) % h.blockSize < h.blockSize := Nat.mod_lt (hi - 1) hbs
  have hHiMul : ((hi - 1) / h.blockSize + 1) * h.blockSize =
      h.blockSize * ((hi - 1) / h.blockSize) + h.blockSize := by
    rw [Nat.add_mul, Nat.one_mul, Nat.mul_comm]
  refine ⟨hFirstLeLast, hLastLtCount, ?_, ?_, ?_, ?_⟩
  · omega
  · omega
  · have : lo - (lo / h.blockSize) * h.blockSize = lo % h.blockSize := by
      have : (lo / h.blockSize) * h.blockSize = h.blockSize * (lo / h.blockSize) := Nat.mul_comm _ _
      omega
    omega
  · omega

end FoldedProofs.CryptoLayout

#!/usr/bin/env bun
/**
 * Shows text as a QR code in the terminal, without sending it anywhere.
 * Used by setup-host.ps1 for the `claudevision://add-host?...` link (it contains the token).
 *
 *   bun show-qr.ts "<text>"
 *
 * A small QR encoder: byte mode, error correction M, versions 1-10 (up to 213 bytes),
 * following the QR Code spec (ISO/IEC 18004). No dependencies.
 */

// ── Tables for error correction level M ────────────────────────────────────
// [total codewords, EC codewords per block, number of blocks] for versions 1..10
const VERSIONS: Array<[number, number, number]> = [
  [26, 10, 1], [44, 16, 1], [70, 26, 1], [100, 18, 2], [134, 24, 2],
  [172, 16, 4], [196, 18, 4], [242, 22, 4], [292, 22, 5], [346, 26, 5],
]
const ALIGNMENT: number[][] = [
  [], [6, 18], [6, 22], [6, 26], [6, 30], [6, 34], [6, 22, 38], [6, 24, 42], [6, 26, 46], [6, 28, 50],
]
const ECL_M_FORMAT_BITS = 0

// ── Reed-Solomon over GF(256) ──────────────────────────────────────────────
function gfMultiply(x: number, y: number): number {
  let z = 0
  for (let i = 7; i >= 0; i--) {
    z = (z << 1) ^ ((z >>> 7) * 0x11d)
    z ^= ((y >>> i) & 1) * x
  }
  return z
}

function rsDivisor(degree: number): number[] {
  const result = new Array(degree).fill(0)
  result[degree - 1] = 1
  let root = 1
  for (let i = 0; i < degree; i++) {
    for (let j = 0; j < degree; j++) {
      result[j] = gfMultiply(result[j], root)
      if (j + 1 < degree) result[j] ^= result[j + 1]
    }
    root = gfMultiply(root, 0x02)
  }
  return result
}

function rsRemainder(data: number[], divisor: number[]): number[] {
  const result = divisor.map(() => 0)
  for (const b of data) {
    const factor = b ^ (result.shift() as number)
    result.push(0)
    divisor.forEach((coef, i) => { result[i] ^= gfMultiply(coef, factor) })
  }
  return result
}

// ── Encoding ───────────────────────────────────────────────────────────────
export function encodeQR(text: string): boolean[][] {
  const bytes = Array.from(new TextEncoder().encode(text))

  // Smallest version that fits.
  let version = 0
  for (let v = 1; v <= VERSIONS.length; v++) {
    const [total, ecPerBlock, blocks] = VERSIONS[v - 1]
    const dataCapacityBits = (total - ecPerBlock * blocks) * 8
    const countBits = v < 10 ? 8 : 16
    if (4 + countBits + bytes.length * 8 <= dataCapacityBits) { version = v; break }
  }
  if (version === 0) throw new Error(`Text too long for this QR encoder (${bytes.length} bytes, max 213)`)

  const [totalCodewords, ecPerBlock, numBlocks] = VERSIONS[version - 1]
  const dataCodewords = totalCodewords - ecPerBlock * numBlocks
  const size = version * 4 + 17

  // Bit stream: mode, count, data, terminator, padding.
  const bits: number[] = []
  const push = (value: number, length: number) => {
    for (let i = length - 1; i >= 0; i--) bits.push((value >>> i) & 1)
  }
  push(0b0100, 4)
  push(bytes.length, version < 10 ? 8 : 16)
  for (const b of bytes) push(b, 8)
  push(0, Math.min(4, dataCodewords * 8 - bits.length))
  while (bits.length % 8 !== 0) bits.push(0)
  const data: number[] = []
  for (let i = 0; i < bits.length; i += 8) data.push(parseInt(bits.slice(i, i + 8).join(''), 2))
  for (let pad = 0xec; data.length < dataCodewords; pad ^= 0xec ^ 0x11) data.push(pad)

  // Split into blocks, add error correction, interleave.
  const numShortBlocks = numBlocks - (totalCodewords % numBlocks)
  const shortBlockLen = Math.floor(totalCodewords / numBlocks)
  const divisor = rsDivisor(ecPerBlock)
  const blocks: number[][] = []
  for (let i = 0, k = 0; i < numBlocks; i++) {
    const dat = data.slice(k, k + shortBlockLen - ecPerBlock + (i < numShortBlocks ? 0 : 1))
    k += dat.length
    const ecc = rsRemainder(dat, divisor)
    if (i < numShortBlocks) dat.push(0)
    blocks.push(dat.concat(ecc))
  }
  const codewords: number[] = []
  for (let i = 0; i < blocks[0].length; i++) {
    blocks.forEach((block, j) => {
      if (i !== shortBlockLen - ecPerBlock || j >= numShortBlocks) codewords.push(block[i])
    })
  }

  // ── Matrix ──
  const modules: boolean[][] = Array.from({ length: size }, () => new Array(size).fill(false))
  const isFunction: boolean[][] = Array.from({ length: size }, () => new Array(size).fill(false))
  const set = (x: number, y: number, dark: boolean) => { modules[y][x] = dark; isFunction[y][x] = true }

  // Timing patterns
  for (let i = 0; i < size; i++) { set(6, i, i % 2 === 0); set(i, 6, i % 2 === 0) }
  // Finder patterns (with separators)
  const finder = (cx: number, cy: number) => {
    for (let dy = -4; dy <= 4; dy++) {
      for (let dx = -4; dx <= 4; dx++) {
        const x = cx + dx, y = cy + dy
        if (x < 0 || y < 0 || x >= size || y >= size) continue
        const dist = Math.max(Math.abs(dx), Math.abs(dy))
        set(x, y, dist !== 2 && dist !== 4)
      }
    }
  }
  finder(3, 3); finder(size - 4, 3); finder(3, size - 4)
  // Alignment patterns
  const align = ALIGNMENT[version - 1]
  for (let i = 0; i < align.length; i++) {
    for (let j = 0; j < align.length; j++) {
      const corner = (i === 0 && j === 0) || (i === 0 && j === align.length - 1) || (i === align.length - 1 && j === 0)
      if (corner) continue
      for (let dy = -2; dy <= 2; dy++) {
        for (let dx = -2; dx <= 2; dx++) {
          set(align[i] + dx, align[j] + dy, Math.max(Math.abs(dx), Math.abs(dy)) !== 1)
        }
      }
    }
  }
  // Reserve format areas (real bits drawn after masking), version info, dark module.
  const drawFormat = (mask: number) => {
    const fmt = (ECL_M_FORMAT_BITS << 3) | mask
    let rem = fmt
    for (let i = 0; i < 10; i++) rem = (rem << 1) ^ ((rem >>> 9) * 0x537)
    const f = ((fmt << 10) | rem) ^ 0x5412
    const bit = (i: number) => ((f >>> i) & 1) === 1
    for (let i = 0; i <= 5; i++) set(8, i, bit(i))
    set(8, 7, bit(6)); set(8, 8, bit(7)); set(7, 8, bit(8))
    for (let i = 9; i < 15; i++) set(14 - i, 8, bit(i))
    for (let i = 0; i < 8; i++) set(size - 1 - i, 8, bit(i))
    for (let i = 8; i < 15; i++) set(8, size - 15 + i, bit(i))
    set(8, size - 8, true)
  }
  drawFormat(0)
  if (version >= 7) {
    let rem = version
    for (let i = 0; i < 12; i++) rem = (rem << 1) ^ ((rem >>> 11) * 0x1f25)
    const v = (version << 12) | rem
    for (let i = 0; i < 18; i++) {
      const dark = ((v >>> i) & 1) === 1
      const a = size - 11 + (i % 3), b = Math.floor(i / 3)
      set(a, b, dark); set(b, a, dark)
    }
  }

  // Data, in the zigzag order.
  let bitIndex = 0
  for (let right = size - 1; right >= 1; right -= 2) {
    if (right === 6) right = 5
    for (let vert = 0; vert < size; vert++) {
      for (let j = 0; j < 2; j++) {
        const x = right - j
        const upward = ((right + 1) & 2) === 0
        const y = upward ? size - 1 - vert : vert
        if (!isFunction[y][x] && bitIndex < codewords.length * 8) {
          modules[y][x] = ((codewords[bitIndex >>> 3] >>> (7 - (bitIndex & 7))) & 1) === 1
          bitIndex++
        }
      }
    }
  }

  // Try all 8 masks; keep the one with the lowest penalty.
  const maskFn = (mask: number, x: number, y: number): boolean => {
    switch (mask) {
      case 0: return (x + y) % 2 === 0
      case 1: return y % 2 === 0
      case 2: return x % 3 === 0
      case 3: return (x + y) % 3 === 0
      case 4: return (Math.floor(x / 3) + Math.floor(y / 2)) % 2 === 0
      case 5: return ((x * y) % 2) + ((x * y) % 3) === 0
      case 6: return (((x * y) % 2) + ((x * y) % 3)) % 2 === 0
      default: return (((x + y) % 2) + ((x * y) % 3)) % 2 === 0
    }
  }
  const applyMask = (mask: number) => {
    for (let y = 0; y < size; y++) {
      for (let x = 0; x < size; x++) {
        if (!isFunction[y][x] && maskFn(mask, x, y)) modules[y][x] = !modules[y][x]
      }
    }
  }
  let bestMask = 0
  let bestPenalty = Infinity
  for (let mask = 0; mask < 8; mask++) {
    applyMask(mask)
    drawFormat(mask)
    const p = penalty(modules)
    if (p < bestPenalty) { bestPenalty = p; bestMask = mask }
    applyMask(mask) // undo (XOR)
  }
  applyMask(bestMask)
  drawFormat(bestMask)
  return modules
}

/** The spec's mask penalty (rules 1-4), simplified but faithful enough to pick a good mask. */
function penalty(m: boolean[][]): number {
  const size = m.length
  let score = 0
  const lines: boolean[][] = []
  for (let i = 0; i < size; i++) {
    lines.push(m[i])
    lines.push(m.map(row => row[i]))
  }
  for (const line of lines) {
    // Rule 1: runs of 5 or more.
    let run = 1
    for (let i = 1; i <= size; i++) {
      if (i < size && line[i] === line[i - 1]) { run++; continue }
      if (run >= 5) score += 3 + (run - 5)
      run = 1
    }
    // Rule 3: finder-like 1011101 with four light modules on one side.
    const s = line.map(b => (b ? '1' : '0')).join('')
    for (const pattern of ['10111010000', '00001011101']) {
      for (let i = s.indexOf(pattern); i !== -1; i = s.indexOf(pattern, i + 1)) score += 40
    }
  }
  // Rule 2: 2x2 blocks.
  for (let y = 0; y < size - 1; y++) {
    for (let x = 0; x < size - 1; x++) {
      const c = m[y][x]
      if (c === m[y][x + 1] && c === m[y + 1][x] && c === m[y + 1][x + 1]) score += 3
    }
  }
  // Rule 4: dark/light balance.
  let dark = 0
  for (const row of m) for (const c of row) if (c) dark++
  const percent = (dark * 100) / (size * size)
  score += Math.floor(Math.abs(percent - 50) / 5) * 10
  return score
}

/** Two rows per line with half-block characters, dark on light, with a 4-module quiet zone. */
export function renderQR(modules: boolean[][]): string {
  const quiet = 4
  const size = modules.length + quiet * 2
  const dark = (x: number, y: number) => {
    const mx = x - quiet, my = y - quiet
    return mx >= 0 && my >= 0 && mx < modules.length && my < modules.length && modules[my][mx]
  }
  const lines: string[] = []
  for (let y = 0; y < size; y += 2) {
    let line = ''
    for (let x = 0; x < size; x++) {
      const top = dark(x, y), bottom = y + 1 < size && dark(x, y + 1)
      // Light modules are drawn as block characters, dark ones as spaces (on a dark terminal).
      if (!top && !bottom) line += '█'
      else if (!top && bottom) line += '▀'
      else if (top && !bottom) line += '▄'
      else line += ' '
    }
    lines.push(line)
  }
  return lines.join('\n')
}

if (import.meta.main) {
  const text = process.argv[2]
  if (!text) {
    console.error('Usage: bun show-qr.ts "<text>"')
    process.exit(1)
  }
  console.log('')
  console.log(renderQR(encodeQR(text)))
  console.log('')
}

/**
 * Zero-dependency deterministic seeded PRNG & property-based testing utility
 * with shrinking for Vitest golden-path, boundary, and adversarial suites.
 */

export class SeededRng {
  private state: number

  constructor(seed: number) {
    this.state = seed >>> 0 || 1
  }

  nextUint32(): number {
    // xorshift32
    let x = this.state
    x ^= x << 13
    x ^= x >>> 17
    x ^= x << 5
    this.state = x >>> 0
    return this.state
  }

  nextFloat(): number {
    return this.nextUint32() / 0x100000000
  }

  int(min: number, max: number): number {
    return min + (this.nextUint32() % (max - min + 1))
  }

  pick<T>(items: readonly T[]): T {
    return items[this.int(0, items.length - 1)]!
  }

  string(alphabet: string, minLen: number, maxLen: number): string {
    const len = this.int(minLen, maxLen)
    let out = ''
    for (let i = 0; i < len; i += 1) {
      out += alphabet[this.int(0, alphabet.length - 1)]!
    }
    return out
  }
}

export function shrinkString(value: string, fails: (candidate: string) => boolean): string {
  let current = value
  let improved = true
  while (improved && current.length > 0) {
    improved = false
    if (current.length >= 2) {
      const mid = Math.floor(current.length / 2)
      for (const candidate of [current.slice(0, mid), current.slice(mid)]) {
        if (fails(candidate)) {
          current = candidate
          improved = true
          break
        }
      }
      if (improved) continue
    }
    for (let i = 0; i < current.length; i += 1) {
      const candidate = current.slice(0, i) + current.slice(i + 1)
      if (fails(candidate)) {
        current = candidate
        improved = true
        break
      }
    }
  }
  return current
}

export function forall<T>(
  generator: (rng: SeededRng) => T,
  assertion: (sample: T) => void,
  options: { examples?: number; seed?: number; shrink?: (sample: T, fails: (c: T) => boolean) => T } = {},
): void {
  const examples = options.examples ?? 150
  const seed = options.seed ?? 20261207
  const rng = new SeededRng(seed)

  for (let i = 0; i < examples; i += 1) {
    const sample = generator(rng)
    try {
      assertion(sample)
    } catch (err) {
      let minimal = sample
      if (options.shrink) {
        minimal = options.shrink(sample, (cand) => {
          try {
            assertion(cand)
            return false
          } catch {
            return true
          }
        })
      }
      throw new Error(
        `Property failed (seed=${seed}, case=${i}, minimal=${JSON.stringify(minimal)}): ${
          err instanceof Error ? err.message : String(err)
        }`,
      )
    }
  }
}

import { distribute, type Candidate } from './distribution.ts'

export const defaults = {
  cross: false, exact: false, amount: 10, k: 2, stratified: true, balancePairs: true,
  mode: 'Assisted', blindPercent: 20, guideline: '', seed: 1,
  audit: false, rate: 5, managers: [] as string[], eligible: [] as string[],
}
export type Config = typeof defaults
export type Allocation = {
  id: string; version: number; reviewers: string[]; mode: string; stratum: string; probability: number; audit: boolean
}

export function overlap(n: number, c: Config) {
  return !c.cross ? 0 : c.exact ? c.amount : Math.max(1, Math.round(n * c.amount / 100))
}

function randomizer(seed: number) {
  return () => {
    seed = (Math.imul(1664525, seed) + 1013904223) >>> 0
    return seed / 4294967296
  }
}

export function allocate(rows: Candidate[], team: string[], counts: number[], config: Config, balance: boolean) {
  const n = rows.length
  const m = overlap(n, config)
  const k = config.k
  const pool = team.filter(id => config.eligible.includes(id))
  const slots = [...counts]
  const cross = team.map(() => 0)
  const pairs = new Map<string, number>()
  const groups = team.map(() => [] as Candidate[])
  const plan: Allocation[] = []
  const fail = (error: string) => ({ error, cross, pairs, groups: [], plan: [] as Allocation[] })
  if (!n || team.length < 2 || new Set(team).size !== team.length) return fail('Choose samples and at least two members.')
  if (config.cross && (!Number.isInteger(k) || k < 2 || pool.length < k)) return fail('Select at least ' + k + ' cross-annotation participants.')
  if (!Number.isSafeInteger(m) || m < 0 || m > n || (config.cross && (config.amount <= 0 || m < 1))) return fail('Invalid overlap.')
  if (counts.length !== team.length || counts.some(x => !Number.isInteger(x) || x < 1 || x > n) ||
      slots.reduce((a, b) => a + b, 0) !== n + m * (k - 1)) return fail('Quotas must match total annotation tasks.')
  const allowed = team.map((id, i) => pool.includes(id) ? i : -1).filter(i => i >= 0)
  if (allowed.reduce((sum, i) => sum + Math.min(m, slots[i]), 0) < m * k)
    return fail('Cross participants have insufficient quota. Adjust quotas or overlap.')
  const random = randomizer(config.seed)
  const shuffle = <T,>(items: T[]) => {
    const copy = [...items]
    for (let i = copy.length - 1; i > 0; i--) {
      const j = Math.floor(random() * (i + 1))
      ;[copy[i], copy[j]] = [copy[j], copy[i]]
    }
    return copy
  }
  // Random-start systematic sampling on shuffled strata gives each row probability m/n.
  const stratum = (r: Candidate) => config.stratified
    ? JSON.stringify([r.language, Math.min(r.tag_count, 4), r.labels]) : 'all'
  const sorted = shuffle(rows).map(row => ({ row, key: stratum(row) }))
  if (config.stratified) sorted.sort((a, b) => a.key < b.key ? -1 : Number(a.key > b.key))
  const start = random()
  const shared = shuffle(Array.from({ length: m }, (_, i) => sorted[Math.floor((i + start) * n / m)].row))
  const ids = new Set(shared.map(r => r.id))
  const blind = config.mode === 'Blind' ? m : config.mode === 'Mixed' ? Math.round(m * config.blindPercent / 100) : 0
  const pair = (i: number, j: number) => [team[i], team[j]].sort().join(':')
  function assign(row: Candidate, indices: number[], mode: string) {
    indices.forEach(i => groups[i].push(row))
    plan.push({ id: row.id, version: row.version, reviewers: indices.map(i => team[i]),
      mode, stratum: stratum(row), probability: m / n, audit: false })
  }
  for (const [t, row] of shared.entries()) {
    const chosen: number[] = []
    const remaining = m - t
    // Spend any capacity that would otherwise be lost on the next iteration first.
    const capacity = allowed.reduce((s, i) => s + Math.min(slots[i], remaining - 1), 0)
    const mandatory = Math.max(0, k * remaining - capacity)
    while (chosen.length < k) {
      const options = shuffle(allowed).filter(i => slots[i] > 0 && !chosen.includes(i)
        && (chosen.length >= mandatory || slots[i] >= remaining))
      const cost = (i: number) => config.balancePairs ? chosen.reduce((s, j) => s + (pairs.get(pair(i, j)) ?? 0), 0) : 0
      const next = options.sort((a, b) => cross[a] - cross[b] || cost(a) - cost(b))[0]
      if (next === undefined) return fail('No feasible distribution for these quotas.')
      for (const j of chosen) pairs.set(pair(next, j), (pairs.get(pair(next, j)) ?? 0) + 1)
      chosen.push(next)
      slots[next]--
      cross[next]++
    }
    assign(row, chosen, t < blind ? 'Blind' : 'Assisted')
  }
  const active = team.map((_, i) => i).filter(i => slots[i])
  const singles = distribute(shuffle(rows.filter(r => !ids.has(r.id))), active.map(i => slots[i]), balance)
  singles.forEach((batch, i) => batch.forEach(row => assign(row, [active[i]], 'Single')))
  if (plan.length !== n || new Set(plan.map(p => p.id)).size !== n) return fail('Duplicate or missing samples.')
  if (config.audit) {
    const strata = new Map<string, Allocation[]>()
    for (const p of plan) {
      const key = [...p.reviewers].sort().join(':')
      if (!strata.has(key)) strata.set(key, [])
      strata.get(key)!.push(p)
    }
    let offset = random()
    for (const batch of strata.values()) {
      offset += batch.length * config.rate / 100
      shuffle(batch).slice(0, Math.floor(offset)).forEach(p => { p.audit = true })
      offset %= 1
    }
  }
  return { groups, cross, pairs, plan, error: '' }
}

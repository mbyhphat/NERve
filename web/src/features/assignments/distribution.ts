export type Candidate = {
  id: string
  sample_index: number
  version: number
  language?: string
  labels?: string[]
  tag_count: number
  completed: boolean
  assigned_to: string[]
}

export function shuffled(rows: Candidate[]) {
  const copy = [...rows]
  for (let i = copy.length - 1; i > 0; i--) {
    const j = Math.floor(Math.random() * (i + 1))
    const previous = copy[i]
    copy[i] = copy[j]
    copy[j] = previous
  }
  return copy
}

export function equalCounts(total: number, members: number) {
  return Array.from({ length: members }, (_, i) => Math.floor(total / members) + Number(i < total % members))
}

// Divide tagged samples proportionally first, then fill remaining slots with untagged samples.
function taggedQuotas(counts: number[], total: number, tagged: number) {
  const quotas = counts.map(count => Math.floor(tagged * count / total))
  const order = counts.map((count, i) => ({ i, remainder: tagged * count % total }))
    .sort((a, b) => b.remainder - a.remainder)
  const extra = tagged - quotas.reduce((sum, count) => sum + count, 0)
  for (const { i } of order.slice(0, extra)) quotas[i]++
  return quotas
}

export function distribute(rows: Candidate[], counts: number[], balance: boolean) {
  if (!rows.length || counts.some(n => !Number.isSafeInteger(n) || n <= 0) ||
    counts.reduce((sum, n) => sum + n, 0) !== rows.length) return []
  let offset = 0
  if (!balance) return counts.map(n => {
    const batch = rows.slice(offset, offset + n)
    offset += n
    return batch
  })

  const tagged = rows.filter(row => row.tag_count > 0).sort((a, b) => b.tag_count - a.tag_count)
  const empty = rows.filter(row => !row.tag_count)
  const quotas = taggedQuotas(counts, rows.length, tagged.length)
  const groups = counts.map(() => ({ samples: [] as Candidate[], tags: 0 }))
  // Give the next heaviest item to the lightest group relative to its quota.
  for (const row of tagged) {
    let next = -1
    for (const [i, group] of groups.entries()) {
      if (group.samples.length >= quotas[i]) continue
      if (next < 0 || group.tags * quotas[next] < groups[next].tags * quotas[i]) next = i
    }
    groups[next].samples.push(row)
    groups[next].tags += row.tag_count
  }
  return groups.map(({ samples }, i) => {
    const remaining = counts[i] - samples.length
    const batch = samples.concat(empty.slice(offset, offset + remaining))
    offset += remaining
    return batch
  })
}

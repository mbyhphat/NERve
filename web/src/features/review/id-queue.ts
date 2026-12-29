import { supabase } from '@/lib/supabase/client'
import type { Database } from '@/lib/supabase/database.types'
import { sampleNumber, type Summary } from './model'
import { parseSampleIds, type parseIdSearch } from './sample-ids'

type SearchScope = Omit<Database['public']['Functions']['search_id_samples']['Args'], 'p_ids' | 'p_indices'>
export type IdQueue = {
  key: string
  rows: Pick<Summary, 'id' | 'sample_index'>[]
  versions?: Map<string, number | undefined>
  scope?: SearchScope
}

// Only load previews for the page being reviewed. A UUID and number can identify the same row.
async function lookup(datasetId: string, ids: string[], indices: number[], signal: AbortSignal, scope?: SearchScope) {
  const rows = new Map<string, Pick<Summary, 'id' | 'sample_index' | 'version'>>()
  const keys = [...ids, ...indices]
  for (let i = 0; i < keys.length; i += 500) {
    const batch = keys.slice(i, i + 500)
    const p_ids = batch.filter(key => typeof key === 'string')
    const request = scope
      ? supabase.rpc('search_id_samples', { ...scope, p_ids, p_indices: batch.filter(key => typeof key === 'number') }, { count: 'exact' })
      : supabase.rpc('list_id_samples', { p_dataset_id: datasetId, p_ids }, { count: 'exact' })
    const { data, error, count } = await request.select('id,sample_index,version').abortSignal(signal)
    if (error) throw error
    if (count != null && count !== data.length) throw new Error('Incomplete ID lookup. Check the API row limit.')
    for (const row of data) rows.set(row.id, row)
  }
  return [...rows.values()].sort((a, b) => a.sample_index - b.sample_index)
}

export async function searchIds(scope: SearchScope, input: ReturnType<typeof parseIdSearch>, signal: AbortSignal) {
  const { ids, indices } = input
  const rows = await lookup(scope.p_dataset_id, ids, indices, signal, scope)
  const matched = new Set(rows.map(row => row.id))
  const numbers = new Set(rows.map(row => row.sample_index))
  const missing = [...ids.filter(id => !matched.has(id)), ...indices.filter(i => !numbers.has(i)).map(sampleNumber)]
  const duplicates = input.duplicates + ids.length + indices.length - rows.length - missing.length
  return { key: crypto.randomUUID(), rows, scope, missing, duplicates }
}

export async function resolveIds(datasetId: string, file: File, signal: AbortSignal) {
  const { versions, duplicates } = parseSampleIds(await file.text())
  const ids = [...versions.keys()]
  const rows = await lookup(datasetId, ids, [], signal)
  const matched = new Set(rows.map(row => row.id))
  const missing = ids.filter(id => !matched.has(id))
  const changed = rows.filter(row => versionChanged(versions, row)).length
  return { key: crypto.randomUUID(), rows, versions, duplicates, missing, changed }
}

export function versionChanged(versions: Map<string, number | undefined> | undefined, row: Pick<Summary, 'id' | 'version'>) {
  const expected = versions?.get(row.id)
  return expected !== undefined && expected !== row.version
}

export async function idSamples(datasetId: string, queue: IdQueue, cursor: number, limit: number,
  signal: AbortSignal, backward = false) {
  const rows = queue.rows
  let index = backward ? rows.findLastIndex(r => r.sample_index < cursor) : rows.findIndex(r => r.sample_index > cursor)
  const page: Summary[] = []
  // A sample may have been deleted, checked or edited since the search.
  while (index >= 0 && index < rows.length && page.length < limit) {
    const count = limit - page.length
    const batch = backward ? rows.slice(Math.max(0, index - count + 1), index + 1) : rows.slice(index, index + count)
    const p_ids = batch.map(row => row.id)
    const request = queue.scope
      ? supabase.rpc('search_id_samples', { ...queue.scope, p_ids, p_indices: [] })
      : supabase.rpc('list_id_samples', { p_dataset_id: datasetId, p_ids })
    const { data, error } = await request.abortSignal(signal)
    if (error) throw error
    page.push(...(backward ? data.reverse() : data))
    index += backward ? -count : count
  }
  return page
}

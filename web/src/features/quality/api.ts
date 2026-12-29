import { useQuery, type QueryClient } from '@tanstack/react-query'
import { supabase } from '@/lib/supabase/client'
import type { Config } from '../assignments/cross-distribution'
import type { Annotation, Draft } from '../review/model'

export type Batch = {
  id: string; dataset_id: string; name: string; dataset: string; config: Config & { shared: number }
  orphaned: { sample: string; index: number; reviewer: string; reviewers: string[]; shared: boolean; version: number; revision: boolean }[]
  participants: string[]; pending: number; uncovered: number; created_at: string; created_by: string
}
export type Task = {
  id: string; sample_index: number; language: string; source: Draft; draft: Draft | null
  checked_at: string | null; revision: number; feedback: string | null; can_edit: boolean
}
export type Answer = { reviewer: string; revision: number; body: Draft; flag: string | null; submitted_at: string }
export type Item = {
  batch: string; sample: string; sample_index: number; language: string; mode: string; source_version: number
  reviewers: string[]; original: Annotation[]; source_text: string; answers: Answer[]; version: number
  current_sample: (Draft & { version: number }) | null
  audit: boolean; disputed: boolean; flagged: boolean; state: string; decision: Draft | null
  history: { action: string; actor: string; details: { note: string; reviewers?: string[] }; created_at: string }[]
  manager: string | null; ready_at: string | null; applied_at: string | null; applied_version: number | null; stratum: string; probability: number
}

export function useQualityAccess(project: string) {
  return useQuery({ queryKey: ['quality-access', project], queryFn: async () => {
    const { data, error } = await supabase.rpc('quality_access', { p_project: project })
    if (error) throw error
    return data
  }, staleTime: 30000 })
}
export function useBatches(project: string, enabled = true) {
  return useQuery({ queryKey: ['quality', 'batches', project], enabled, queryFn: async () => {
    const { data, error } = await supabase.rpc('quality_batches', { p_project: project })
    if (error) throw error
    return data as Batch[]
  }, refetchInterval: 60000 })
}
async function pages<T extends { sample_index: number }>(id: string, scope: string, signal: AbortSignal) {
  const rows: T[] = []
  for (;;) {
    const p_after = rows.at(-1)?.sample_index ?? -1
    const { data, error } = await (scope === 'tasks'
      ? supabase.rpc('quality_tasks', { p_assignment: id, p_after })
      : supabase.rpc('quality_report', { p_batch: id, p_after, p_scope: scope })).abortSignal(signal)
    if (error) throw error
    const page = data as T[]
    rows.push(...page)
    if (page.length < 200) return rows
  }
}
export function useTasks(id: string) {
  return useQuery({ queryKey: ['quality', 'tasks', id], queryFn: ({ signal }) => pages<Task>(id, 'tasks', signal),
    gcTime: 0, refetchOnMount: 'always' })
}
export function useReport(id: string, scope = 'agreement') {
  return useQuery({ queryKey: ['quality', 'report', id, scope], queryFn: ({ signal }) => pages<Item>(id, scope, signal),
    gcTime: 0, refetchInterval: 60000 })
}
export function refresh(client: QueryClient) {
  for (const prefix of ['quality', 'assignments', 'samples', 'statistics', 'bulk-assignment'])
    void client.invalidateQueries({ queryKey: [prefix] })
}

import { strToU8, zipSync } from 'fflate'
import type { Batch, Item } from './api.ts'
import type { analyze, Intervals } from './metrics.ts'

function csv(rows: Record<string,unknown>[]) {
  const columns = Object.keys(rows[0] ?? {})
  function cell(v: unknown) {
    const prefix = typeof v==='string' && /^[\s]*[=+@-]/.test(v) ? "'" : ''
    return '"' + prefix + String(v ?? '').replaceAll('"','""') + '"'
  }
  return [columns.join(','), ...rows.map(row => columns.map(k=>cell(row[k])).join(','))].join('\r\n')
}

export function archive(batch: Batch, selected: Item[], reviewers: string[], report: ReturnType<typeof analyze>,
  intervals: Intervals, filters: { mode: string; language: string; label: string; iterations: number; stratified: boolean }) {
  const ids = new Map<string,string>()
  function alias(id: string) {
    if (!ids.has(id)) ids.set(id,'R'+(ids.size+1))
    return ids.get(id)!
  }
  const config = batch.config
  const included = new Set(report.units.map(u=>u.index))
  const rows = selected.filter(q=>included.has(q.sample_index))
  const omitIdentity = (key: string, value: unknown) => ['id','tagged_by','tagged_at','origin'].includes(key) ? undefined : value
  const metadata = { ...config, ...filters, stratified:config.stratified, bootstrapStratified:filters.stratified, batch:batch.id, dataset:batch.dataset_id,
    participants:batch.participants.map(alias), eligible:config.eligible.map(alias), managers:config.managers.map(alias),
    selected:reviewers.map(alias), excluded:batch.participants.filter(id=>!reviewers.includes(id)).map(alias),
    counts:report.counts, version:'qc-v1', offsets:'UTF-16 [start,end)', tokenizer:'Unicode L/M/N runs or individual non-space symbols, BIO v1',
    matching:'exact label + bounds; relaxed IoU >= 0.5 one-to-one; pooled unordered pairs; initial submissions only',
    support:'sum of mentions on both sides of comparisons', bootstrap:'95% percentile by sample, LCG32',
    gamma:'uv run scripts/quality_gamma.py agreement.zip' }
  const jsonl = (fn: (row: Item) => unknown) => rows.map(q=>JSON.stringify(fn(q),omitIdentity)).join('\n')
  const files = {
    'experiment_config.json': JSON.stringify(metadata,null,2),
    'overall_metrics.csv': csv([report.metrics]),
    'pairwise_metrics.csv': csv(report.pairwise.map(({ id,...rest })=>({ pair:id.split(':').map(alias).join(':'),...rest }))),
    'label_metrics.csv': csv(report.perLabel),
    'disagreement_types.csv': csv(Object.entries(report.issues).map(([issue,count])=>({ issue,count }))),
    'corrections.csv': csv(Object.entries(report.corrections).map(([kind,f1])=>({ kind,f1 }))),
    'confusion.csv': csv(Object.entries(report.confusion).map(([pair,count])=>({ pair,count }))),
    'confidence_intervals.csv': csv(Object.entries(intervals).map(([metric,v])=>({ metric,...v }))),
    'submissions.jsonl': jsonl(q=>({ sample:q.sample, index:q.sample_index, language:q.language, mode:q.mode,
      source_version:q.source_version, source_text:q.source_text, original:q.original,
      answers:q.answers.filter(a=>a.revision===1 && reviewers.includes(a.reviewer)).map(a=>({
        reviewer:alias(a.reviewer), body:a.body, submitted_at:a.submitted_at,
      })) })),
    'sampling_metadata.jsonl': jsonl(q=>({ sample:q.sample, stratum:q.stratum, probability:q.probability, audit:q.audit })),
    'adjudications.jsonl': jsonl(q=>({ sample:q.sample, state:q.state, applied_at:q.applied_at,
      manager:q.manager && alias(q.manager), decision:q.decision })),
  }
  return zipSync(Object.fromEntries(Object.entries(files).map(([name,data])=>[name,strToU8(data)])))
}

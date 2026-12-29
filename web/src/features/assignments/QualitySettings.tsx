import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { useProject } from '../projects/useProject'
import type { AssignmentProps } from './AssignmentForm'
import type { Config, allocate } from './cross-distribution'

type Members = AssignmentProps['members']
export function QualitySettings({ qc, set, team, managers, result, counts, total, tasks, shared, busy }: {
  qc: Config; set: (v: Config) => void; team: Members; managers: Members; result?: ReturnType<typeof allocate>
  counts: number[]; total: number; tasks: number; shared: number; busy: boolean
}) {
  const { names } = useProject()
  function toggle(field: 'eligible' | 'managers', id: string) {
    set({ ...qc, [field]: qc[field].includes(id) ? qc[field].filter(x => x !== id) : [...qc[field], id] })
  }
  function number(field: 'amount' | 'k' | 'rate' | 'blindPercent' | 'seed', label: string, max: number, min = 1) {
    return <label>{label}<Input type="number" min={min} max={max} value={qc[field]}
      onChange={e => set({ ...qc, [field]: Number(e.target.value) })} /></label>
  }
  function check(field: 'cross' | 'audit' | 'balancePairs' | 'stratified' | 'exact', label: string) {
    return <label className="flex gap-2"><input type="checkbox" checked={qc[field]}
      onChange={e => set({ ...qc, [field]: e.target.checked })} />{label}</label>
  }
  return <fieldset disabled={busy} className="panel padded space-y-4">
    <h2>Quality control</h2>
    {check('cross','Enable cross-annotation')}
    {qc.cross && <>
      <div className="grid gap-3 sm:grid-cols-3">
        {number('amount', qc.exact ? 'Shared samples' : 'Overlap (%)', qc.exact ? total : 100)}
        {number('k','Annotators per sample',team.length,2)}
        <label>Annotation mode<select className="w-full" value={qc.mode}
          onChange={e => set({ ...qc, mode: e.target.value })}>
          <option>Assisted</option><option>Blind</option><option>Mixed</option></select></label>
        {qc.mode === 'Mixed' && number('blindPercent','Blind (%)',99)}
        {check('exact','Use exact count')}
        {check('stratified','Stratified sampling')}
        {check('balancePairs','Balance reviewer pairs')}
      </div>
      <div className="flex gap-3 flex-wrap items-center"><strong>Cross-annotation participants</strong>
        <Button type="button" variant="outline" size="sm" onClick={() => set({ ...qc, eligible: team.map(m => m.user_id) })}>Select all for cross-annotation</Button>
        <Button type="button" variant="ghost" size="sm" onClick={() => set({ ...qc, eligible: [] })}>Clear selection</Button></div>
      {team.map(({ user_id: id, email }, i) => <label key={id} className="flex gap-2 flex-wrap">
        <input type="checkbox" aria-label={'Cross-annotate ' + (names.get(id) ?? email ?? id)}
          checked={qc.eligible.includes(id)} onChange={() => toggle('eligible', id)} />
        {names.get(id) ?? email ?? id}
        {result && !result.error && <span className="ml-auto tabular-nums">{counts[i]-result.cross[i]} single · {result.cross[i]} shared</span>}
      </label>)}
      {!!result?.pairs.size && <details><summary>Reviewer pairs ({result.pairs.size})</summary>
        {[...result.pairs].map(([key,n]) => <p key={key}>{key.split(':').map(id => names.get(id) ?? id.slice(0,8)).join(' × ')} · {n}</p>)}
      </details>}
      <p>Unchecked members receive only single samples. Blind work requires non-admin reviewers and samples outside calibration.</p>
    </>}
    {check('audit','Enable random manager audit')}
    {qc.audit && number('rate','Audit (%)',100,0)}
    {result && <>
      <p>Disagreements and flags require independent review. Leave managers unchecked to allow all managers.</p>
      {managers.map(({ user_id: id, email }) => <label key={id} className="flex gap-2"><input type="checkbox"
        checked={qc.managers.includes(id)} onChange={() => toggle('managers',id)} />Manager · {names.get(id) ?? email ?? id}</label>)}
      <label>Guideline version<Input value={qc.guideline} maxLength={120} onChange={e => set({ ...qc, guideline: e.target.value })} /></label>
      {number('seed','Sampling seed',4294967295,0)}
      <strong>{total} unique · {shared} shared · {tasks} total tasks · {tasks-total} extra</strong>
      {!result.error && <p>{result.plan.filter(p=>p.mode==='Blind').length} blind · {result.plan.filter(p=>p.mode==='Assisted').length} assisted · {result.plan.filter(p=>p.audit).length} selected for audit</p>}
      <p>Custom quotas include shared tasks. QC uses pending, unassigned samples only.</p>
      {result.error && <p role="alert">{result.error}</p>}
    </>}
  </fieldset>
}

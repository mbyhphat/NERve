import { useMemo, useState } from 'react'
import { useSearchParams } from 'react-router-dom'
import { useMutation, useQueryClient } from '@tanstack/react-query'
import { Empty, Failure, Loading } from '@/components/layout/Feedback'
import { PageHeading } from '@/components/layout/PageHeading'
import { Button } from '@/components/ui/button'
import { Textarea } from '@/components/ui/textarea'
import { supabase } from '@/lib/supabase/client'
import { formatSupabaseError } from '@/lib/supabase/errors'
import { useProject } from '../projects/useProject'
import { isAdmin } from '../projects/access'
import { useAssignmentMembers, useProjectMembers, useProjectLabels } from '../projects/queries'
import { Comparison } from '../calibration/Comparison'
import { report } from '../calibration/agreement'
import { sampleNumber, type Draft } from '../review/model'
import { refresh, useBatches, useQualityAccess, useReport, type Item, type Batch } from './api'
import { AgreementDashboard, AuditDashboard } from './Dashboard'

export function QualityReview({ userId }: { userId: string }) {
  const [params, set] = useSearchParams()
  const batches = useBatches(useProject().id)
  if (batches.isPending) return <Loading />
  if (batches.error) return <Failure error={batches.error} retry={batches.refetch} />
  const dataset = params.get('dataset')
  const list = batches.data.filter(b => !dataset || b.dataset_id === dataset)
  const batch = list.find(b => b.id === params.get('batch')) ?? list[0]
  const view = params.get('view') || 'queue'
  return <>
    <PageHeading title="Quality Review" />
    <div className="flex flex-wrap gap-3">
      <select aria-label="Quality dataset" value={dataset ?? ''} onChange={e => set({ view, dataset: e.target.value })}>
        <option value="">All datasets</option>
        {[...new Map(batches.data.map(b => [b.dataset_id,b.dataset]))].map(([id,name]) => <option key={id} value={id}>{name}</option>)}
      </select>
      {!!batch && <select aria-label="Quality batch" value={batch.id} onChange={e => set({ view, dataset: dataset || '', batch: e.target.value })}>
        {list.map(b => <option key={b.id} value={b.id}>{b.dataset} · {b.name} ({b.pending} pending{b.uncovered ? ', ' + b.uncovered + ' without a manager' : ''})</option>)}
      </select>}
    </div>
    {!batch ? <Empty title="No quality batches">No batches available for this selection and permission.</Empty> : <>
      <div className="segmented">
        {['Queue','Agreement','Audit'].map(v => <button key={v} aria-pressed={view===v.toLowerCase()}
          onClick={() => set({ view: v.toLowerCase(), batch: batch.id, dataset: dataset || '' })}>{v}</button>)}
      </div>
      {!!batch.orphaned.length && <Reassign batch={batch} />}
      {!!batch.uncovered && <MissingManager key={batch.id} batch={batch} />}
      <Contents key={batch.id+view} batch={batch} view={view} userId={userId} batches={list} />
    </>}
  </>
}

function MissingManager({ batch }: { batch: Batch }) {
  const project = useProject()
  const admin = isAdmin(project.role)
  const restricted = batch.config.managers.length > 0
  const members = useAssignmentMembers(project.id, admin && restricted)
  const access = useQualityAccess(project.id)
  const client = useQueryClient()
  const add = useMutation({
    mutationFn: async (id: string) => {
      const { error } = await supabase.rpc('add_quality_manager', { p_batch: batch.id, p_manager: id })
      if (error) throw error
    },
    onSuccess: () => refresh(client),
  })
  return <section className="panel padded space-y-2">
    <p role="alert">{batch.uncovered} {batch.uncovered === 1 ? 'sample needs' : 'samples need'} an independent manager.
      These samples stay out of QC Ready until approved.</p>
    {!admin ? <p>Ask a project admin to assign another manager.</p> : <>
      <p>Grant another reviewer manager access in Settings if needed.
        {restricted && ' Add an independent manager to this batch to allow review.'}</p>
      {restricted && members.data?.filter(m => !batch.config.managers.includes(m.user_id)
        && (isAdmin(m.role) || access.data?.includes(m.user_id))).map(m => {
        const name = project.names.get(m.user_id) ?? m.email ?? m.user_id
        return <Button key={m.user_id} variant="outline" disabled={add.isPending} onClick={() => {
          if (window.confirm('Give ' + name + ' manager access to the entire batch “' + batch.name + '”?')) add.mutate(m.user_id)
        }}>Add {name} to batch</Button>
      })}
      {add.error && <p role="alert">{formatSupabaseError(add.error)}</p>}
    </>}
  </section>
}

function Reassign({ batch }: { batch: Batch }) {
  const project=useProject()
  const members=useProjectMembers(project.id,isAdmin(project.role))
  const client=useQueryClient()
  const move=useMutation({
    mutationFn: async ({ task, to }: { task: Batch['orphaned'][number]; to?: string }) => {
      const { error }=await supabase.rpc('reassign_quality',{ p_batch:batch.id,p_sample:task.sample,
        p_version:task.version,p_from:task.reviewer,p_to:to })
      if (error) throw error
    },
    onSuccess:()=>refresh(client),
  })
  return <details className="panel padded">
    <summary>Unavailable reviewers · {batch.orphaned.length} affected tasks</summary>
    <p>Reassign unsubmitted work within the original pool. If no one qualifies, restore the original reviewer.
      For missing revisions, return the original submission to manager review.</p>
    {batch.orphaned.slice(0,50).map(task=><div key={task.sample+task.reviewer} className="flex flex-wrap gap-2 items-center">
      {sampleNumber(task.index)} · {project.names.get(task.reviewer) ?? task.reviewer.slice(0,8)}
      {task.revision ? <Button disabled={move.isPending} onClick={()=>{
        if (window.confirm('Return this submission for manager review?')) move.mutate({task})
      }}>Return to queue</Button> : members.data?.filter(m=>m.role!=='viewer' && !task.reviewers.includes(m.user_id)
        && (task.shared ? batch.config.eligible : batch.participants).includes(m.user_id)).map(m=>
        <Button key={m.user_id} size="sm" variant="outline" disabled={move.isPending} onClick={()=>{
          if (window.confirm('Reassign this task and clear the former reviewer’s private draft?'))
            move.mutate({task,to:m.user_id})
        }}>Assign to {project.names.get(m.user_id) ?? m.user_id.slice(0,8)}</Button>)}
    </div>)}
    {move.error && <p role="alert">{formatSupabaseError(move.error)}</p>}
  </details>
}

function Contents({ batch, view, userId, batches }: { batch: Batch; view: string; userId: string; batches: Batch[] }) {
  const query = useReport(batch.id, view==='audit' ? 'all' : view)
  if (query.error) return <Failure error={query.error} retry={query.refetch} />
  if (!query.data) return <Loading />
  if (view==='agreement') return <AgreementDashboard batch={batch} items={query.data} batches={batches} />
  if (view==='audit') return <AuditDashboard items={query.data} batch={batch} />
  return <Queue batch={batch} userId={userId} items={query.data} />
}

const queues = {
  Pending: (q: Item) => q.state==='review' || q.state==='resubmitted',
  Disagreements: (q: Item) => q.disputed && q.state==='review',
  'Random audit': (q: Item) => q.audit && !q.disputed && q.state==='review',
  Flagged: (q: Item) => q.flagged && q.state==='review',
  'Changes requested': (q: Item) => q.state==='revision',
  Resubmitted: (q: Item) => q.state==='resubmitted',
  Resolved: (q: Item) => q.state==='applied' && !!q.manager,
}
function comparison(q: Item, hidden: boolean) {
  const ids = q.reviewers.map((id,i) => hidden ? 'Rater ' + (i+1) : id)
  const answers = Object.fromEntries(q.answers.map(a => [ids[q.reviewers.indexOf(a.reviewer)], {
    annotations: a.body.annotations, edited_text: a.body.text, version: a.revision,
  }]))
  return report([{
    sample_index: q.sample_index, language: q.language, text: q.source_text, original: q.original,
    answers, decision: q.decision?.annotations ?? null, decision_text: q.decision?.text ?? null,
    decision_version: q.version, current_sample: q.current_sample ?? { text: q.source_text, annotations: q.original, version: q.source_version },
    applied_version: q.state==='applied' ? q.applied_version : null, note: q.history.at(-1)?.details.note ?? null,
  }], ids).rows[0]
}
function Queue({ batch, items, userId }: { batch: Batch; items: Item[]; userId: string }) {
  const project = useProject()
  const labels = useProjectLabels(project.id)
  const [queue, choose] = useState<keyof typeof queues>('Pending')
  const [index, select] = useState<number>()
  const [hidden, hide] = useState(false)
  const [reviewer, filter] = useState('')
  const [label, setLabel] = useState('')
  const [requested, request] = useState<string[]>([])
  const [feedback, change] = useState('')
  const client = useQueryClient()
  const [issue, setIssue] = useState('')
  const [manager, setManager] = useState('')
  const [search, setSearch] = useState('')
  const candidates = useMemo(() => items.filter(q => queues[queue](q) && (!reviewer || q.reviewers.includes(reviewer))
    && (!manager || q.manager===manager)
    && (!search || sampleNumber(q.sample_index).includes(search) || q.sample===search)
    && (!label || q.original.some(t => t.label===label) || q.answers.some(a => a.body.annotations.some(t => t.label===label))))
    .map(q => ({ q, row: comparison(q,hidden) })), [items,queue,reviewer,manager,label,search,hidden])
  const matches = candidates.filter(({row}) => !issue || row.conflicts.includes(issue))
  const filtered = matches.map(x=>x.q)
  const rows = matches.map(x=>x.row)
  const pos = filtered.findIndex(q => q.sample_index===index)
  const q = filtered[pos]
  const decide = useMutation({
    mutationFn: async ({ action, body, note }: { action: string; body?: Draft; note: string }) => {
      const { error } = await supabase.rpc('decide_quality', {
        p_batch: batch.id, p_sample: q.sample, p_version: q.version, p_action: action,
        p_body: body && { text: body.text, annotations: body.annotations }, p_note: note,
        p_reviewers: action==='request' ? requested : [],
      })
      if (error) throw error
    },
    onSuccess: (_, { action }) => {
      if (action !== 'save') open(filtered.slice(pos+1).find(x => !x.reviewers.includes(userId))?.sample_index)
      refresh(client)
    },
  })
  function open(i?: number) {
    decide.reset()
    select(i)
    request([])
    change('')
  }
  const name = (id: string) => project.names.get(id) ?? id.slice(0,8)
  const editable = q && queues.Pending(q) && !q.reviewers.includes(userId)
    && (!batch.config.managers.length || batch.config.managers.includes(userId))
  if (q) return <>
    <label><input type="checkbox" checked={hidden} onChange={() => hide(!hidden)} /> Hide reviewer names</label>
    {q.answers.filter(a => a.flag).map(a => <p key={a.reviewer+a.revision}>Flag · {a.flag}</p>)}
    {!editable && queues.Pending(q) && <p>An independent manager assigned to this batch must review this sample.</p>}
    {q.history.length>0 && <details><summary>Review history</summary>
      {q.history.map((h,i) => <p key={i}>{h.created_at} · {h.action} · {h.details.note}</p>)}</details>}
    <Comparison key={q.sample+q.version} quality row={rows[pos]} rows={rows} select={open} labels={labels.data ?? []}
      userId={userId} editable={editable} busy={decide.isPending} reset={decide.reset}
      error={decide.error ? formatSupabaseError(decide.error) : ''}
      resolve={(_,body,note) => decide.mutate({ action:'save', body, note })}
      accept={editable ? (_,body,note) => decide.mutate({ action:'approve', body, note }) : undefined}
      apply={editable ? item => decide.mutate({ action:'approve', body:q.decision!, note:item.note ?? '' }) : undefined} />
    {editable && <section className="panel padded space-y-3">
      <h3>Request changes</h3>
      {q.reviewers.map((id,i) => <label key={id} className="mr-4"><input type="checkbox" checked={requested.includes(id)}
        onChange={e => request(e.target.checked ? [...requested,id] : requested.filter(r => r!==id))} />
        {hidden ? 'Rater ' + (i+1) : name(id)}</label>)}
      <Textarea placeholder="Feedback for selected reviewers" value={feedback} onChange={e => change(e.target.value)} />
      <Button disabled={decide.isPending || !feedback.trim() || !requested.length}
        onClick={() => decide.mutate({ action:'request', note:feedback })}>Request changes</Button>
    </section>}
  </>
  return <>
    <div className="flex flex-wrap gap-2">{(Object.keys(queues) as (keyof typeof queues)[]).map(k =>
      <Button key={k} size="sm" variant={queue===k?'default':'outline'} onClick={() => { choose(k); setManager(''); setIssue('') }}>
        {k} ({items.filter(queues[k]).length})</Button>)}</div>
    <div className="flex gap-2 flex-wrap">
      <input className="rounded-md border px-3 text-sm" placeholder="Sample number or UUID" value={search}
        onChange={e=>setSearch(e.target.value.trim())} />
      <select aria-label="Issue" value={issue} onChange={e=>setIssue(e.target.value)}>
        <option value="">All issues</option>
        {['Missing / extra','Split / merge','Label','Boundary','Mixed','Different texts'].map(k=><option key={k}>{k}</option>)}
      </select>
      {queue==='Resolved' && <select aria-label="Manager" value={manager} onChange={e=>setManager(e.target.value)}>
        <option value="">All managers</option>
        {[...new Set(items.flatMap(q=>q.manager?[q.manager]:[]))].map(id=><option key={id} value={id}>{name(id)}</option>)}
      </select>}
      <select aria-label="Reviewer" value={reviewer} onChange={e => filter(e.target.value)}>
        <option value="">All reviewers</option>{batch.participants.map(id => <option key={id} value={id}>{name(id)}</option>)}</select>
      <select aria-label="Label" value={label} onChange={e => setLabel(e.target.value)}>
        <option value="">All labels</option>{labels.data?.map(l => <option key={l}>{l}</option>)}</select>
      <Button disabled={!filtered.length} onClick={() => open(filtered.find(x => !x.reviewers.includes(userId))?.sample_index ?? filtered[0].sample_index)}>Review next</Button>
    </div>
    {!filtered.length && <p>No samples in this queue.</p>}
    <section className="divide-y">{filtered.map((x,i) => <button key={x.sample} className="list-row w-full text-left"
      onClick={() => open(x.sample_index)}>
      <strong>{sampleNumber(x.sample_index)}</strong>
      <span>{rows[i].conflicts.join(' · ') || (x.flagged ? 'Flagged' : x.audit ? 'Audit' : 'Agreement')}</span>
      <span>{rows[i].agreement===null ? '—' : Math.round(rows[i].agreement!*100)+'%'}</span>
      <span>{x.reviewers.includes(userId) ? 'Your submission' : x.state}</span>
    </button>)}</section>
  </>
}

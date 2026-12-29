import { useState, type FormEvent } from 'react'
import { skipToken, useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { useNavigate } from 'react-router-dom'
import { Empty, Failure, Loading } from '@/components/layout/Feedback'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table'
import { supabase } from '@/lib/supabase/client'
import { formatSupabaseError } from '@/lib/supabase/errors'
import { useDatasets } from '../datasets/queries'
import { projectPath } from '../projects/access'
import { useProject } from '../projects/useProject'
import { parseSampleIds } from '../review/sample-ids'
import { sampleNumber } from '../review/model'
import { formatCount, percent } from '../statistics/model'
import type { AssignmentProps } from './AssignmentForm'
import { allocate, defaults, overlap } from './cross-distribution'
import { QualitySettings } from './QualitySettings'
import { useQualityAccess } from '../quality/api'
import { distribute, equalCounts, shuffled, type Candidate } from './distribution'

export function BulkAssignmentForm({ members, initialDataset, sampleIds, open }: AssignmentProps) {
  const project = useProject()
  const navigate = useNavigate()
  const client = useQueryClient()
  const datasets = useDatasets(project.id)
  const [dataset, setDataset] = useState(initialDataset)
  const datasetId = datasets.data?.find(d => d.id === dataset)?.id ?? (sampleIds ? undefined : datasets.data?.[0]?.id)
  const [byId, setById] = useState(true)
  const [upload, setUpload] = useState<{ file?: File; revision: number }>({ revision: 0 })
  const [excludeCompleted, setExcludeCompleted] = useState(true)
  const [excludeAssigned, setExcludeAssigned] = useState(true)
  const [shuffle, setShuffle] = useState(true)
  const [balance, setBalance] = useState(true)
  const [custom, setCustom] = useState(false)
  const [selected, setSelected] = useState<string[]>([])
  const [amounts, setAmounts] = useState<Record<string, string>>({})
  const [qc, setQc] = useState(() => ({ ...defaults, seed: crypto.getRandomValues(new Uint32Array(1))[0] }))
  const access = useQualityAccess(project.id)
  const quality = qc.cross || qc.audit
  const eligible = members.filter(m => m.role !== 'viewer')
  const team = eligible.filter(m => selected.includes(m.user_id))

  const teamIds = team.map(m => m.user_id)
  const config = { ...qc, k: qc.cross ? qc.k : 2, eligible: qc.cross ? qc.eligible.filter(id => teamIds.includes(id)) : [], balance }
  function select(ids: string[]) {
    setSelected(ids)
    setQc({ ...qc, eligible: qc.eligible.filter(id => ids.includes(id)) })
  }
  const preview = useQuery({
    queryKey: ['bulk-assignment', datasetId, byId, sampleIds, upload.revision],
    queryFn: datasetId && (!byId || sampleIds || upload.file) ? async ({ signal }) => {
      const parsed = byId && upload.file ? parseSampleIds(await upload.file.text()) : undefined
      if (parsed?.duplicates) throw new Error('Remove duplicate IDs before assigning samples.')
      const ids = parsed ? [...parsed.versions.keys()] : sampleIds
      const { data, error } = await supabase.rpc('bulk_assignment_samples', {
        p_dataset: datasetId, p_sample_ids: ids,
      }).abortSignal(signal)
      if (error) throw error
      const rows = data as Candidate[]
      const found = new Set(rows.map(r => r.id))
      return { rows, random: shuffled(rows), missing: ids?.filter(id => !found.has(id)) ?? [] }
    } : skipToken,
    staleTime: Infinity, gcTime: 0, retry: false,
  })
  const source = (shuffle && !quality ? preview.data?.random : preview.data?.rows) ?? []
  const completed = source.filter(r => (quality || excludeCompleted) && r.completed)
  const assigned = source.filter(r => (!(quality || excludeCompleted) || !r.completed) && (quality || excludeAssigned) && r.assigned_to.length)
  const available = source.filter(r => (!(quality || excludeCompleted) || !r.completed) && (!(quality || excludeAssigned) || !r.assigned_to.length))
  const shared = overlap(available.length, config)
  const tasks = available.length + shared * (config.k - 1)
  const counts = custom ? team.map(m => Number(amounts[m.user_id] || 0)) : equalCounts(tasks, team.length)
  const remaining = tasks - counts.reduce((sum, n) => sum + n, 0)
  const blanks = team.filter(m => !amounts[m.user_id])
  function fillRemaining() {
    const split = equalCounts(remaining, blanks.length)
    setAmounts({ ...amounts, ...Object.fromEntries(blanks.map((m, i) => [m.user_id, String(split[i])])) })
  }
  const result = quality ? allocate(available, teamIds, counts, config, balance) : undefined
  const managers = eligible.filter(m => m.role !== 'reviewer' || access.data?.includes(m.user_id))
  const invalidBlind = result?.plan.some(p => p.mode === 'Blind' &&
    team.some(m => m.role !== 'reviewer' && p.reviewers.includes(m.user_id)))
  const pool = managers.filter(m => !qc.managers.length || qc.managers.includes(m.user_id))
  const uncovered = result?.plan.filter(p => !pool.some(m => !p.reviewers.includes(m.user_id))) ?? []
  const missing = uncovered.some(p => p.mode !== 'Single' || p.audit)
  const groups = result?.groups ?? distribute(available, counts, balance)
  const allocations = groups.flatMap((group, i) => group.map(({ id, version }) => ({ id, version, assignee: team[i].user_id })))
  const overlaps = allocations.length - new Set(allocations.map(a => a.id)).size
  const conflicts = groups.flatMap((group, i) => group.filter(r => r.assigned_to.includes(team[i].user_id)))
  const ready = preview.isSuccess && !preview.isFetching && !preview.data.missing.length &&
    team.length >= 2 && groups.length === team.length && !conflicts.length && (quality ? !result?.error && !missing && !invalidBlind : !overlaps)
  const create = useMutation({
    mutationFn: async (name: string) => {
      if (result) {
        const { error } = await supabase.rpc('create_quality_batch', {
          p_dataset: datasetId!, p_name: name, p_config: { ...config, shared }, p_plan: result.plan,
        })
        if (error) throw error
        return
      }
      const { error } = await supabase.rpc('create_bulk_assignment', {
        p_dataset: datasetId!, p_name: name, p_exclude_assigned: excludeAssigned, p_exclude_completed: excludeCompleted,
        p_allocations: allocations,
      })
      if (error) throw error
    },
    onSuccess: async () => {
      await client.invalidateQueries({ queryKey: ['assignments', project.id] })
      void client.invalidateQueries({ queryKey: ['quality'] })
      void navigate(projectPath(project.id, 'assignments') + '?dataset=' + datasetId)
    },
  })
  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (!ready || create.isPending) return
    create.mutate(String(new FormData(event.currentTarget).get('name')).trim())
  }
  if (datasets.isError) return <Failure error={datasets.error} retry={datasets.refetch} />
  if (!datasets.data) return <Loading />
  if (!datasets.data.length) return <Empty title="No datasets">Import a dataset before assigning samples.</Empty>
  if (!datasetId) return <Empty title="Dataset unavailable">Reopen the dataset and select the ID file again.</Empty>
  return <form className="max-w-4xl space-y-5" onSubmit={submit}>
    <fieldset className="grid min-w-0 gap-5 sm:grid-cols-2" disabled={create.isPending}>
      <label className="grid gap-2 sm:col-span-2">Assignment name
        <Input name="name" required maxLength={160} pattern=".*\S.*" placeholder="Fold 1 · Remaining samples" />
      </label>
      <label className="grid gap-2 min-w-0">Dataset
        <select value={datasetId} disabled={!!sampleIds} onChange={e => setDataset(e.target.value)}>
          {datasets.data.map(d => <option key={d.id} value={d.id}>{d.name}</option>)}
        </select>
      </label>
      <label className="grid gap-2 min-w-0">Sample source
        <select value={byId ? 'ids' : 'dataset'} disabled={!!sampleIds} onChange={e => {
          setById(e.target.value === 'ids')
          setUpload({ revision: upload.revision + 1 })
        }}>
          <option value="ids">Sample IDs</option><option value="dataset">Entire dataset</option>
        </select>
      </label>
      {byId && !sampleIds && <label className="grid min-w-0 gap-2 sm:col-span-2">Sample ID file
        <Input type="file" accept=".json,.jsonl,.csv" required onChange={e =>
          setUpload({ file: e.target.files?.[0], revision: upload.revision + 1 })} />
        <span className="text-sm text-muted-foreground">Upload one UUID list or JSON, JSONL or CSV rows with sample_id.</span>
      </label>}
    </fieldset>
    {preview.isFetching && <p role="status">Checking samples…</p>}
    {preview.isError && <p role="alert" className="text-destructive">{formatSupabaseError(preview.error)}</p>}
    {preview.data && <section className="rounded-lg border bg-muted/40 p-4 space-y-2">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <strong role="status">{formatCount(source.length)} {byId
          ? 'of ' + formatCount(source.length + preview.data.missing.length) + ' IDs matched' : 'samples in dataset'}</strong>
        <Button type="button" size="sm" variant="outline" disabled={preview.isFetching || create.isPending}
          onClick={() => { create.reset(); void preview.refetch() }}>Refresh preview</Button>
      </div>
      {!!preview.data.missing.length && <details className="text-destructive">
        <summary className="cursor-pointer">Some IDs are missing. Check the dataset or file.</summary>
        <pre className="max-h-40 overflow-auto">{preview.data.missing.join('\n')}</pre>
      </details>}
      <p>{formatCount(available.length)} available · Excluded {formatCount(completed.length)} completed and {formatCount(assigned.length)} already assigned</p>
      {!!(completed.length + assigned.length) && <details>
        <summary className="cursor-pointer text-sm">View excluded samples</summary>
        <div className="max-h-40 overflow-auto text-sm">
          {!!completed.length && <p>Completed · {completed.map(r => sampleNumber(r.sample_index)).join(', ')}</p>}
          {!!assigned.length && <p>Assigned · {assigned.map(r => sampleNumber(r.sample_index)).join(', ')}</p>}
        </div>
      </details>}
    </section>}
    <fieldset className="min-w-0 space-y-4" disabled={create.isPending}>
      <label className="grid gap-2 max-w-sm">Distribution method
        <select value={custom ? 'custom' : 'equal'} onChange={e => setCustom(e.target.value === 'custom')}>
          <option value="equal">Equal distribution</option><option value="custom">Custom distribution</option>
        </select>
      </label>
      <div className="grid gap-3 sm:grid-cols-2">
        <label className="flex gap-2 items-center"><input type="checkbox" disabled={quality} checked={quality || shuffle}
          onChange={e => setShuffle(e.target.checked)} />Shuffle before splitting</label>
        <label className="flex gap-2 items-center"><input type="checkbox" checked={balance}
          onChange={e => setBalance(e.target.checked)} />Balance by tag count</label>
        <label className="flex gap-2 items-center"><input type="checkbox" disabled={quality} checked={quality || excludeAssigned}
          onChange={e => setExcludeAssigned(e.target.checked)} />Exclude already assigned samples</label>
        <label className="flex gap-2 items-center"><input type="checkbox" disabled={quality} checked={quality || excludeCompleted}
          onChange={e => setExcludeCompleted(e.target.checked)} />Exclude completed samples</label>
      </div>
      {balance && <p className="text-sm">Distribute samples with and without tags proportionally, then balance the number of tags per member.</p>}
      {!quality && !excludeAssigned && <p className="text-sm">Samples awaiting another member’s check may be assigned again.</p>}
      <div className="flex items-center justify-between flex-wrap gap-2 pt-2">
        <h2>Participants</h2>
        <label className="flex gap-2 items-center">
          <input type="checkbox" checked={!!eligible.length && team.length === eligible.length}
            onChange={e => select(e.target.checked ? eligible.map(m => m.user_id) : [])} />Select all
        </label>
      </div>
      <Table aria-label="Assignment preview">
        <TableHeader><TableRow>
          <TableHead>Member · {team.length} selected</TableHead>
          {['Samples', 'Share', 'With tags', 'No tags', 'Total tags'].map(title =>
            <TableHead className="text-right" key={title}>{title}</TableHead>)}
        </TableRow></TableHeader>
        <TableBody>{eligible.map(m => {
          const id = m.user_id
          const name = project.names.get(id) ?? m.email ?? id
          const i = team.indexOf(m)
          const group = groups[i]
          const tagged = group?.filter(r => r.tag_count > 0).length
          return <TableRow key={id}>
            <TableCell className="whitespace-normal min-w-40">
              <label className="flex items-center gap-2 wrap-anywhere">
                <input type="checkbox" checked={i >= 0} onChange={e =>
                  select(e.target.checked ? [...selected, id] : selected.filter(uid => uid !== id))} />
                {name}
              </label>
            </TableCell>
            <TableCell className="text-right">{i < 0 ? '—' : custom ?
              <Input type="number" min={1} max={available.length} required aria-label={'Samples for ' + name}
                className="ml-auto h-8 w-24 text-right" value={amounts[id] ?? ''}
                onChange={e => setAmounts({ ...amounts, [id]: e.target.value })} /> : formatCount(counts[i])}</TableCell>
            <TableCell className="text-right">{i < 0 || !available.length ? '—' : percent(counts[i], tasks) + '%'}</TableCell>
            <TableCell className="text-right">{tagged ?? '—'}</TableCell>
            <TableCell className="text-right">{group ? group.length - tagged : '—'}</TableCell>
            <TableCell className="text-right">{group ? formatCount(group.reduce((n, r) => n + r.tag_count, 0)) : '—'}</TableCell>
          </TableRow>
        })}</TableBody>
      </Table>
      {custom && <Button type="button" variant="outline" disabled={!blanks.length || remaining < blanks.length}
        onClick={fillRemaining}>Distribute remaining equally</Button>}
    </fieldset>
    <QualitySettings qc={qc} set={setQc} team={team} managers={managers} result={result}
      counts={counts} total={available.length} tasks={tasks} shared={shared} busy={create.isPending} />
    {invalidBlind && <p role="alert">Remove admins from the blind participant pool or choose Assisted mode.</p>}
    {missing ? <p role="alert" className="text-destructive">
      Shared and audited samples need an independent manager. Adjust the participants, audit or manager selection.
    </p> : uncovered.length > 0 && <p role="status">
      {formatCount(uncovered.length)} single {uncovered.length === 1 ? 'sample' : 'samples'} can be completed directly.
      Flagged samples will wait for another manager.
    </p>}
    {team.length < 2 && <p>Select at least two members.</p>}
    {preview.data && <div className="space-y-2 border-t pt-4">
      <p className="font-medium">{formatCount(available.length)} available · {formatCount(tasks - remaining)} assigned
        {' · '}{formatCount(Math.abs(remaining))} {remaining < 0 ? 'over limit' : 'unassigned'}
        {!quality && !!groups.length && ' · ' + formatCount(overlaps) + ' overlaps within this group'}</p>
      {(!available.length || tasks < team.length) && <p role="alert">Not enough available samples for this team.</p>}
      {!quality && custom && !groups.length && <p>Enter a positive whole number for each member. The total must match available samples.</p>}
      {!!conflicts.length && <p role="alert" className="text-destructive">
        {conflicts.length} samples are already assigned to the same member. Exclude already assigned samples or change the split.
      </p>}
    </div>}
    {create.isError && <p role="alert" className="text-destructive">{formatSupabaseError(create.error)}</p>}
    <div className="flex flex-wrap gap-2">
      <Button type="button" variant="outline" disabled={create.isPending} onClick={() => open()}>Cancel</Button>
      <Button type="submit" disabled={!ready || create.isPending}>
        {create.isPending ? 'Assigning…' : 'Create ' + team.length + ' assignments'}
      </Button>
    </div>
  </form>
}

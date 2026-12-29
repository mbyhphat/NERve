import { useMemo, useState } from 'react'
import { Button } from '@/components/ui/button'
import { Table, TableHeader, TableHead, TableBody, TableRow, TableCell } from '@/components/ui/table'
import { ReviewerId } from '../review/ReviewerId'
import { sampleNumber } from '../review/model'
import { report, type Report, type Row } from './agreement'
import { Comparison, type DecisionProps } from './Comparison'

export function Results(props: DecisionProps & {
  items: Row['item'][]; members: string[]; close: () => void; applyAgreed?: (rows: Row[]) => void
}) {
  const { items, members, userId, editable, busy, close, applyAgreed } = props
  const [tab, setTab] = useState('Overview')
  const [index, select] = useState<number>()
  const [conflict, setConflict] = useState('')
  const [label, setLabel] = useState('')
  const [status, setStatus] = useState('')
  const [textFilter, setTextFilter] = useState('')
  const [sort, setSort] = useState('Agreement')
  const summary = useMemo(() => report(items, members), [items, members])
  const disputes = summary.rows.filter(row => row.groups.length > 1)
  const agreed = summary.rows.filter(row => state(row) === 'Agreed' && row.item.current_sample && row.item.applied_version == null)
  const unresolved = disputes.filter(row => !row.item.decision)
  const resolved = disputes.length - unresolved.length
  const applied = items.filter(item => item.applied_version != null).length
  const pending = items.length - unresolved.length - applied
  const different = summary.rows.filter(r => r.different).length
  const source = tab === 'Disagreements' ? disputes : summary.rows
  const rows = source.filter(row => (!label || row.labels.includes(label)) &&
    (!conflict || row.conflicts.includes(conflict)) && (!status || state(row) === status) &&
    (!textFilter || (textFilter === 'different' ? row.different : row.edited && (textFilter === 'edited' || !row.different))))
  if (sort === 'Agreement') rows.sort((a, b) => (a.agreement ?? 2) - (b.agreement ?? 2))
  const row = rows.find(r => r.item.sample_index === index)
  function changeTab(next: string) {
    setTab(next)
    select(undefined)
    setConflict('')
    setLabel('')
    setStatus('')
    setTextFilter('')
    setSort(next === 'Disagreements' ? 'Agreement' : 'Sample')
  }
  if (row) {
    return <Comparison {...props} row={row} rows={rows} key={index}
      resolve={(item, draft, note, done) => props.resolve(item, draft, note, done ?? (() => setStatus('')))}
      select={i => {
        props.reset()
        select(i)
        window.scrollTo(0, 0)
      }} />
  }
  return <>
    <div className="segmented overflow-x-auto" role="group" aria-label="Results">
      {['Overview', 'Disagreements', 'Samples'].map(t =>
        <button key={t} aria-pressed={tab === t} onClick={() => changeTab(t)}>{t}</button>)}
    </div>
    {tab === 'Overview' ? <>
      <section aria-label="Round progress" className="space-y-3">
        <h2>Round progress</h2>
        <div className="grid gap-5 sm:grid-cols-2 lg:grid-cols-4">
          <Metric title="Resolved" value={resolved + ' / ' + disputes.length}
            detail={disputes.length ? percent(resolved / disputes.length) + ' of disagreements' : 'No disagreements'} />
          <Metric title="Applied to dataset" value={applied + ' / ' + items.length} />
          <Metric title="Pending application" value={pending + ' / ' + items.length} />
          <Metric title="Overall completion" value={percent(items.length ? applied / items.length : null)} />
        </div>
        <p className="text-sm">Pending application includes agreed and resolved samples awaiting application.
          Overall completion is the percentage of all samples applied to the dataset.</p>
      </section>
      <h2>Agreement</h2>
      <div className="grid gap-5 sm:grid-cols-2 lg:grid-cols-4">
        <Metric title="Annotation agreement" value={percent(summary.annotation)}
          count={summary.rows.filter(r => r.agreement !== null).length} />
        <Metric title="Correction agreement" value={percent(summary.correction)}
          count={summary.rows.filter(r => r.hasCorrections).length} />
        <Metric title="Fully agreed" value={items.length === different ? '—' :
          (items.length - disputes.length) + ' / ' + (items.length - different)} />
        <Metric title="Unresolved" value={unresolved.length + ' / ' + disputes.length} />
        <Metric title="Text edited" value={summary.rows.filter(r => r.edited).length + ' / ' + items.length} />
        <Metric title="Different texts" value={different + ' / ' + items.length} />
        <Metric title="Label + value F1" value={percent(summary.value)}
          count={summary.rows.filter(r => r.value !== null).length} />
      </div>
      <p className="text-sm">Scores average pairwise F1 across submissions. Annotation compares exact ranges and labels on identical texts.
        Correction compares edits only on the original text when either reviewer changed tags.
        Different texts use exact labels and values, counting repeats and ignoring offsets.
        Fully agreed counts identical answers among samples where everyone used the same text.
        Sample counts include any eligible pair. Final decisions never affect scores.</p>
      <div className="flex gap-3 flex-wrap">
        <Button onClick={() => changeTab('Disagreements')}>Review disagreements ({disputes.length})</Button>
        {applyAgreed && <Button variant="outline" disabled={busy || !agreed.length} onClick={() => {
          if (window.confirm('Accept & Apply ' + agreed.length + ' agreed ' + (agreed.length === 1 ? 'sample' : 'samples') +
            '? This will replace dataset text and tags, mark the samples completed under your name and lock their decisions.')) {
            applyAgreed(agreed)
          }
        }}>Accept &amp; Apply All Agreed</Button>}
        {editable && <Button variant="outline" disabled={busy || !!unresolved.length}
          onClick={() => { if (window.confirm('Close this round and lock decisions?')) close() }}>Close round</Button>}
      </div>
      <Statistics summary={summary} userId={userId} />
      <section className="space-y-3">
        <h2>Decision summary</h2>
        {!summary.rows.some(r => r.item.decision) && <p>No decisions recorded yet.</p>}
        {summary.rows.filter(r => r.item.decision).map(r =>
          <div key={r.item.sample_index} className="border-t pt-3 space-y-1 wrap-anywhere">
            <button className="text-link font-medium underline underline-offset-4" onClick={() => {
              changeTab('Samples')
              select(r.item.sample_index)
            }}>View decision {sampleNumber(r.item.sample_index)}{r.item.decision_text && ' · Text edited'}
              {r.labels.length > 0 && ' · ' + r.labels.join(', ')}</button>
            {r.item.applied_version != null && <span> · Applied to dataset · v{r.item.applied_version}</span>}
            <p className="whitespace-pre-wrap">{r.item.note || 'No note'}</p>
          </div>)}
      </section>
    </> : <>
      <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-5">
        <select aria-label="Filter text changes" value={textFilter} onChange={e => setTextFilter(e.target.value)}>
          <option value="">All texts</option><option value="edited">Text edited</option>
          <option value="different">Different texts</option><option value="same">Same text edits</option>
        </select>
        <select aria-label="Filter label" value={label} onChange={e => setLabel(e.target.value)}>
          <option value="">All labels</option>
          {[...new Set(source.flatMap(r => r.labels))].sort().map(l => <option key={l}>{l}</option>)}
        </select>
        <select aria-label="Filter conflict" value={conflict} onChange={e => setConflict(e.target.value)}>
          <option value="">All conflicts</option>
          {[...new Set(disputes.flatMap(r => r.conflicts))].map(c => <option key={c}>{c}</option>)}
        </select>
        <select aria-label="Filter resolution" value={status} onChange={e => setStatus(e.target.value)}>
          <option value="">All statuses</option>
          <option>Unresolved</option><option>Resolved</option>{tab === 'Samples' && <option>Agreed</option>}
        </select>
        <select aria-label="Sort by" value={sort} onChange={e => setSort(e.target.value)}>
          <option value="Agreement">Lowest agreement first</option><option value="Sample">Sample number</option>
        </select>
      </div>
      {!rows.length ? <p>No matching samples.</p> :
        <Table>
          <Head columns={['Sample', 'Annotation', 'Label + value', 'Conflict', 'Status']} />
          <TableBody>{rows.map(r => <TableRow key={r.item.sample_index}>
            <TableCell><button className="font-medium text-link underline underline-offset-4"
              onClick={() => select(r.item.sample_index)}>{sampleNumber(r.item.sample_index)}</button>
              {r.edited && <span className="ml-2 rounded bg-muted px-2 py-1 text-xs">Text edited</span>}</TableCell>
            <TableCell>{percent(r.agreement)}</TableCell>
            <TableCell>{percent(r.value)}</TableCell>
            <TableCell className="whitespace-normal">{r.conflicts.join(', ') || '—'}</TableCell>
            <TableCell className={state(r) === 'Unresolved' ? 'text-amber-800' : 'text-link'}>{state(r)}</TableCell>
          </TableRow>)}</TableBody>
        </Table>}
    </>}
  </>
}

function state(row: Row) {
  return row.item.decision ? 'Resolved' : row.groups.length === 1 ? 'Agreed' : 'Unresolved'
}

function percent(value: number | null) {
  return value === null ? '—' : Number((value * 100).toFixed(1)) + '%'
}

function Metric({ title, value, count, detail }: { title: string; value: string; count?: number; detail?: string }) {
  return <div className="border-l-2 border-primary pl-4">
    <p>{title}</p><strong className="text-3xl">{value}</strong>
    {detail && <p className="text-sm">{detail}</p>}
    {count !== undefined && <p className="text-sm">{count} {count === 1 ? 'sample' : 'samples'}</p>}
  </div>
}

function Head({ columns }: { columns: string[] }) {
  return <TableHeader><TableRow>{columns.map(c => <TableHead key={c}>{c}</TableHead>)}</TableRow></TableHeader>
}

function Statistics({ summary, userId }: { summary: Report; userId: string }) {
  return <>
    <section className="space-y-4">
      <h2>Agreement by label</h2>
      {!summary.labels.length && <p>No tags on comparable texts.</p>}
      {summary.labels.map(({ label, agreement }) => <div className="flex gap-4 items-center" key={label}>
        <span className="w-2/5 wrap-anywhere">{label}</span>
        <div className="flex-1 h-2 bg-muted"><div className="bg-primary h-full" style={{ width: percent(agreement) }} /></div>
        <span className="w-16 text-right">{percent(agreement)}</span>
      </div>)}
    </section>
    <section className="space-y-4">
      <h2>Pairwise agreement</h2>
      <Table>
        <Head columns={['Reviewers', 'Annotation', 'Correction', 'Label + value']} />
        <TableBody>{summary.pairs.map(p => <TableRow key={p.a + p.b}>
          <TableCell><ReviewerId id={p.a} userId={userId} /> · <ReviewerId id={p.b} userId={userId} /></TableCell>
          <TableCell>{percent(p.annotation)} · {p.sameText} samples</TableCell>
          <TableCell>{percent(p.correction)} · {p.corrections} samples</TableCell>
          <TableCell>{percent(p.value)} · {p.different} samples</TableCell>
        </TableRow>)}</TableBody>
      </Table>
    </section>
    <section className="space-y-4">
      <h2>Changes from original</h2>
      <p className="text-sm">Tag counts exclude each reviewer's text edits.</p>
      <Table>
        <Head columns={['Reviewer', 'Kept', 'Added', 'Removed', 'Edited']} />
        <TableBody>{Object.entries(summary.counts).map(([id, c]) => <TableRow key={id}>
          <TableCell><ReviewerId id={id} userId={userId} /></TableCell>
          <TableCell>{c.kept}</TableCell><TableCell>{c.added}</TableCell>
          <TableCell>{c.removed}</TableCell><TableCell>{c.edited}</TableCell>
        </TableRow>)}</TableBody>
      </Table>
    </section>
  </>
}

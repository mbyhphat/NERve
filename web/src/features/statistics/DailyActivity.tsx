import { useState } from 'react'
import { useQuery } from '@tanstack/react-query'
import { ChevronDown } from 'lucide-react'
import { Empty, Failure, Loading } from '@/components/layout/Feedback'
import { Input } from '@/components/ui/input'
import { Table, TableBody, TableCell, TableFooter, TableHead, TableHeader, TableRow } from '@/components/ui/table'
import { supabase } from '@/lib/supabase/client'
import { useAssignments } from '../assignments/queries'
import { useAssignmentMembers } from '../projects/queries'
import { useProject } from '../projects/useProject'
import { activityDates, localDate, offsetDay, summarizeActivity, type ActivityReport } from './activityModel'
import { completionPercent, formatCount } from './model'
import { CumulativeChart } from './CumulativeChart'

function ProgressCells({ row }: { row: ActivityReport['team'] }) {
  return <>
    <TableCell className="font-semibold">{formatCount(row.total)}</TableCell>
    <TableCell>{formatCount(row.done)} / {formatCount(row.assigned)} · {completionPercent(row.done, row.assigned)}%</TableCell>
    <TableCell>{row.active}</TableCell>
    <TableCell>{row.average.toFixed(1)}</TableCell>
  </>
}

type DayViewProps = { report: ActivityReport; day: string; select: (day: string) => void }

function DailyChecks({ report, day, select }: DayViewProps) {
  const { rows, team, dates } = report
  const peak = rows.reduce((max, row) => Math.max(max, ...row.counts), 1)
  const fixed = 'sticky left-0 z-10 bg-background max-w-40 truncate'
  return <section className="panel padded">
    <h2>Daily checks</h2>
    <p>Each sample counts once per assignment. Progress includes all checks through {dates.at(-1)} for current assignments.
      Select a date for details.</p>
    <Table aria-label="Daily checks" className="tabular-nums">
      <TableHeader><TableRow>
        <TableHead className={fixed}>Reviewer</TableHead>
        <TableHead>In range</TableHead><TableHead>Progress</TableHead>
        <TableHead>Active days</TableHead><TableHead>Avg / active day</TableHead>
        {dates.map(d => <TableHead key={d} className="p-0">
          <button className="px-2 py-3 hover:underline aria-pressed:bg-teal-800 aria-pressed:text-white"
            aria-pressed={d === day} aria-label={'Details for ' + d} onClick={() => select(d)}>
            {d.slice(5).replace('-', '/')}
          </button>
        </TableHead>)}
      </TableRow></TableHeader>
      <TableBody>{rows.map(row => <TableRow key={row.id}>
        <TableCell className={fixed} title={row.name}>{row.name}</TableCell>
        <ProgressCells row={row} />
        {row.counts.map((n, i) => <TableCell key={dates[i]} className={n ? 'font-medium' : 'text-muted-foreground'}
          title={row.name + ' · ' + dates[i] + ' · ' + n + ' checked'}
          style={{ backgroundColor: n ? 'rgba(45, 212, 191, ' + (0.12 + n / peak * 0.55) + ')' : undefined }}>
          {formatCount(n)}
        </TableCell>)}
      </TableRow>)}</TableBody>
      <TableFooter><TableRow>
        <TableCell className={fixed}>Team</TableCell><ProgressCells row={team} />
        {team.counts.map((n, i) => <TableCell key={dates[i]}>{formatCount(n)}</TableCell>)}
      </TableRow></TableFooter>
    </Table>
  </section>
}

function DayDetails({ report, day, select }: DayViewProps) {
  const time = new Intl.DateTimeFormat(undefined, { hour: '2-digit', minute: '2-digit', hourCycle: 'h23' })
  return <section className="panel padded">
    <div className="section-heading">
      <h2>Day details</h2>
      <div className="relative">
        <select aria-label="Detail date" value={day} onChange={e => select(e.target.value)}>
          {report.dates.map(date => <option key={date}>{date}</option>)}
        </select>
        <ChevronDown size={16} />
      </div>
    </div>
    <Table aria-label="Day details" className="tabular-nums">
      <TableHeader><TableRow>
        {['Reviewer', 'Checked', 'First check', 'Last check', 'Changed', 'Revised', 'Text edited', 'Tags added',
          'Tags removed', 'Tags edited'].map(label => <TableHead key={label}>{label}</TableHead>)}
      </TableRow></TableHeader>
      <TableBody>{report.rows.map(row => {
        const d = row.days[day] ?? {}
        return <TableRow key={row.id}>
          <TableCell className="sticky left-0 max-w-40 truncate bg-background" title={row.name}>{row.name}</TableCell>
          <TableCell>{formatCount(d.checked ?? 0)}</TableCell>
          <TableCell>{d.first_check ? time.format(new Date(d.first_check)) : '—'}</TableCell>
          <TableCell>{d.last_check ? time.format(new Date(d.last_check)) : '—'}</TableCell>
          {[d.changed, d.revised, d.text_edits, d.added, d.removed, d.edited].map((n, i) =>
            <TableCell key={i}>{formatCount(n ?? 0)}</TableCell>)}
        </TableRow>
      })}</TableBody>
    </Table>
    <p className="text-sm">Changed counts samples edited at or after the reviewer’s first check. Revised counts those edited later.
      Edits can include changes from Review on the same samples. Tag columns count individual changes.</p>
  </section>
}

export function DailyActivity({ datasetId, scope, onScope }: {
  datasetId: string; scope: string; onScope: (value: string) => void
}) {
  const project = useProject()
  const assignments = useAssignments(true)
  const members = useAssignmentMembers(project.id, true)
  const name = (id: string) => project.names.get(id) ?? members.data?.find(m => m.user_id === id)?.email ?? id.slice(0, 8)
  const list = assignments.data?.filter(a => a.dataset_id === datasetId) ?? []
  const groups = new Map(list.flatMap(a => a.bulk_id ? [[a.bulk_id, a] as const] : []))
  const valid = scope === 'all' || groups.has(scope) || list.some(a => a.id === scope)
  const zone = Intl.DateTimeFormat().resolvedOptions().timeZone
  const today = localDate()
  const [preset, setPreset] = useState('7')
  const [start, setStart] = useState(offsetDay(today, -6))
  const [end, setEnd] = useState(today)
  const [selected, select] = useState('')
  const from = preset === 'custom' ? start : offsetDay(today, 1 - Number(preset))
  const to = preset === 'custom' ? end : today
  const dates = activityDates(from, to)
  const day = dates.includes(selected) ? selected : to
  const query = useQuery({
    queryKey: ['statistics', datasetId, 'activity', scope, from, to, zone],
    enabled: valid && !!dates.length && !!list.length,
    refetchInterval: 30000,
    queryFn: async ({ signal }) => {
      const { data, error } = await supabase.rpc('assignment_daily_activity', {
        p_dataset_id: datasetId, p_assignment: scope === 'all' ? undefined : scope,
        p_from: from, p_to: to, p_timezone: zone,
      }).abortSignal(signal)
      if (error) throw error
      return data
    },
  })
  if (assignments.isPending) return <Loading />
  if (assignments.isError) return <Failure error={assignments.error} retry={assignments.refetch} />
  if (!list.length) return <Empty title="No assignments">Create an assignment for this dataset to track daily checks.</Empty>
  const report = summarizeActivity(query.data ?? [], dates, name)
  return <>
    <div className="space-y-3">
      <div className="flex flex-wrap gap-4">
        <label className="min-w-0 basis-64 grow space-y-1">Assignment
          <div className="relative">
            <select aria-label="Assignment" value={scope} onChange={e => onScope(e.target.value)}>
              {!valid && <option value={scope} disabled>Unavailable assignment</option>}
              <option value="all">All assignments</option>
              {!!groups.size && <optgroup label="Bulk assignments">
                {[...groups].map(([id, a]) => <option key={id} value={id}>
                  {a.name} · Team · {localDate(new Date(a.created_at))} · {id.slice(0, 6)}
                </option>)}
              </optgroup>}
              <optgroup label="Individual assignments">
                {list.map(a => <option key={a.id} value={a.id}>
                  {a.name} · {name(a.assignee)} · {localDate(new Date(a.created_at))} · {a.id.slice(0, 6)}
                </option>)}
              </optgroup>
            </select>
            <ChevronDown size={16} />
          </div>
        </label>
        <label className="basis-44 grow space-y-1">Date range
          <div className="relative">
            <select aria-label="Date range" value={preset} onChange={e => {
              setStart(from); setEnd(to); setPreset(e.target.value); select('')
            }}>
              {[7, 14, 30].map(n => <option key={n} value={n}>Last {n} days</option>)}
              <option value="custom">Custom</option>
            </select>
            <ChevronDown size={16} />
          </div>
        </label>
        {preset === 'custom' && <>
          <label className="min-w-0 grow space-y-1">From<Input type="date" value={start} onChange={e => setStart(e.target.value)} /></label>
          <label className="min-w-0 grow space-y-1">To<Input type="date" value={end} onChange={e => setEnd(e.target.value)} /></label>
        </>}
      </div>
      {!valid ? <p role="alert">Choose an assignment from this dataset.</p>
        : !dates.length ? <p role="alert">Choose a start and end date in order. The range can include up to 366 days.</p>
        : <p className="text-sm">{from} – {to} · {zone} · Refreshes every 30 seconds</p>}
    </div>
    {valid && !!dates.length && (query.isPending ? <Loading />
      : query.isError ? <Failure error={query.error} retry={query.refetch} />
      : <>
        <DailyChecks report={report} day={day} select={select} />
        <DayDetails report={report} day={day} select={select} />
        <CumulativeChart report={report} />
      </>)}
  </>
}

import { useQuery } from '@tanstack/react-query'
import { Link, useSearchParams } from 'react-router-dom'
import { DailyActivity } from './DailyActivity'
import { Failure, Loading } from '@/components/layout/Feedback'
import { DatasetScope } from '@/features/datasets/DatasetScope'
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table'
import { supabase } from '@/lib/supabase/client'
import { isAdmin, projectPath } from '../projects/access'
import { useProject } from '../projects/useProject'
import { ReviewerId } from '../review/ReviewerId'
import { completionPercent, formatCount } from './model'
import { useStatistics } from './queries'
import { LabelDistribution } from './LabelDistribution'
import { TextEditStatistics } from './TextEditStatistics'

function DailyCompletions({ datasetId }: { datasetId: string }) {
  const zone = Intl.DateTimeFormat().resolvedOptions().timeZone
  const query = useQuery({
    queryKey: ['statistics', datasetId, 'daily', zone],
    queryFn: async ({ signal }) => {
      const { data, error } = await supabase.rpc('daily_completions', {
        p_dataset_id: datasetId, p_timezone: zone,
      }).abortSignal(signal)
      if (error) throw error
      return data
    },
  })
  if (query.isPending) return <Loading />
  if (query.isError) return <Failure error={query.error} retry={query.refetch} />
  const peak = Math.max(1, ...query.data.map(row => row.completed))
  return (
    <section className="panel padded">
      <h2>Daily completions</h2>
      <p>Last 14 days in {zone}. Each completed sample counts once on its latest completion date.</p>
      <div className="daily-chart">
        {query.data.map(row => (
          <div key={row.day} title={row.day + ' · ' + formatCount(row.completed)}>
            <strong>{formatCount(row.completed)}</strong>
            <div><span style={{ height: row.completed / peak * 100 + '%' }} /></div>
            <time dateTime={row.day}>{row.day.slice(5).replace('-', '/')}</time>
          </div>
        ))}
      </div>
    </section>
  )
}

function Report({ datasetId }: { datasetId: string }) {
  const project = useProject()
  const query = useStatistics(datasetId)
  if (query.isPending) return <Loading />
  if (query.isError) return <Failure error={query.error} retry={query.refetch} />
  const stats = query.data
  const review = projectPath(project.id, 'review') + '?dataset=' + datasetId
  return (
    <>
      <section className="panel padded">
        <div className="section-heading">
          <h2>{completionPercent(stats.completed, stats.total)}% complete</h2>
          {isAdmin(project.role) && <Link className="text-link underline"
            to={projectPath(project.id, 'exports') + '?dataset=' + datasetId}>Export dataset</Link>}
        </div>
        <progress aria-label="Dataset completion" className="report-progress" value={stats.completed} max={stats.total || 1} />
        <div className="flex flex-wrap gap-x-6 gap-y-2">
          <strong>{formatCount(stats.total)} samples</strong>
          {(['completed', 'pending'] as const).map(status =>
            <Link key={status} to={review + '&status=' + status} className={'status hover:underline ' + status}>
              {formatCount(stats[status])} {status}
            </Link>)}
        </div>
        <p>{formatCount(stats.approved)} locked · {formatCount(stats.completed - stats.approved)} completed and still editable</p>
      </section>
      <DailyCompletions datasetId={datasetId} />
      <section className="panel padded">
        <h2>Reviewer activity</h2>
        {stats.reviewers.length ? <Table>
          <TableHeader><TableRow>
            <TableHead>Reviewer</TableHead>
            <TableHead className="text-right">Completed</TableHead><TableHead className="text-right">Locked</TableHead>
          </TableRow></TableHeader>
          <TableBody>{stats.reviewers.map(row => (
            <TableRow key={row.id}>
              <TableCell><ReviewerId id={row.id} /></TableCell>
              <TableCell>{formatCount(row.completed)}</TableCell><TableCell>{formatCount(row.approved)}</TableCell>
            </TableRow>
          ))}</TableBody>
        </Table> : <p>No reviews recorded yet.</p>}
      </section>
      {isAdmin(project.role) && <TextEditStatistics datasetId={datasetId} />}
      <LabelDistribution labels={stats.labels} />
    </>
  )
}

export function Statistics() {
  const project = useProject()
  const [params, setParams] = useSearchParams()
  const scope = params.get('activity')
  return <DatasetScope title="Statistics">{id => <>
    <div className="segmented" role="group" aria-label="Statistics view">
      <button aria-pressed={!scope} onClick={() => setParams({ dataset: id })}>Dataset overview</button>
      <button aria-pressed={!!scope} onClick={() => setParams({ dataset: id, activity: scope || 'all' })}>Daily activity</button>
    </div>
    {project.qualityManager && <div className="flex flex-wrap gap-4">
      <Link className="text-link underline" to={'../quality?view=agreement&dataset=' + id}>Agreement</Link>
      <Link className="text-link underline" to={'../quality?view=audit&dataset=' + id}>Quality audit</Link>
    </div>}
    {scope ? <DailyActivity datasetId={id} scope={isAdmin(project.role) ? scope : 'all'}
      onScope={activity => setParams({ dataset: id, activity }, { replace: true })} /> : <Report datasetId={id} />}
  </>}</DatasetScope>
}

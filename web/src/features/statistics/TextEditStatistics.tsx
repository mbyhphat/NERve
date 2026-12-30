import { useState } from 'react'
import { useInfiniteQuery, useQuery } from '@tanstack/react-query'
import { Failure, Loading } from '@/components/layout/Feedback'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table'
import { supabase } from '@/lib/supabase/client'
import { useAssignmentMembers } from '../projects/queries'
import { useProject } from '../projects/useProject'
import { sampleNumber } from '../review/model'
import { activityDate, checkTime } from './activityModel'
import { formatCount, percent } from './model'

type Range = { p_dataset_id: string; p_from?: string; p_to?: string }

function TextEditHistory({ range, reviewer, name, close }: {
  range: Range; reviewer: string; name: string; close: () => void
}) {
  const history = useInfiniteQuery({
    queryKey: ['statistics', range.p_dataset_id, 'text-edit-history', reviewer, range],
    initialPageParam: undefined as number | undefined,
    queryFn: async ({ pageParam, signal }) => {
      const { data, error } = await supabase.rpc('text_edit_history', {
        ...range, p_reviewer: reviewer, p_before: pageParam,
      }).abortSignal(signal)
      if (error) throw error
      return { edits: data.slice(0, 20), cursor: data.length > 20 ? data[19].event_id : undefined }
    },
    getNextPageParam: page => page.cursor,
  })
  return <section aria-label="Text edit history" className="space-y-3 border-t pt-4">
    <div className="section-heading">
      <h3 className="wrap-anywhere">Text edits · {name}</h3>
      <Button variant="outline" size="sm" onClick={close}>Close history</Button>
    </div>
    {history.isPending ? <Loading /> : history.isError ? <Failure error={history.error} retry={history.refetch} />
      : !history.data.pages[0].edits.length ? <p>No text edits found.</p>
      : <>
        <p className="text-sm">Only changed text is shown. Each save appears separately, newest first.</p>
        <ol className="divide-y text-sm">
          {history.data.pages.flatMap(page => page.edits).map(edit => (
            <li key={edit.event_id} className="grid gap-2 py-3 sm:grid-cols-[10rem_1fr_1fr]">
              <div className="flex flex-wrap gap-x-3 sm:flex-col">
                <code>{sampleNumber(edit.sample_index)}</code>
                <time className="text-muted-foreground" dateTime={edit.created_at}>
                  {activityDate(new Date(edit.created_at))} {checkTime(edit.created_at)}
                </time>
              </div>
              <div className="min-w-0">
                <strong>Before</strong>
                <div className="whitespace-pre-wrap wrap-anywhere">{edit.removed_text
                  ? <del className="bg-red-50 text-destructive">{edit.removed_text}</del> : '—'}</div>
              </div>
              <div className="min-w-0">
                <strong>After</strong>
                <div className="whitespace-pre-wrap wrap-anywhere">{edit.added_text
                  ? <ins className="bg-teal-50 text-teal-900 no-underline">{edit.added_text}</ins> : '—'}</div>
              </div>
            </li>
          ))}
        </ol>
        {history.hasNextPage && <Button variant="outline" size="sm" disabled={history.isFetchingNextPage}
          onClick={() => history.fetchNextPage()}>Older edits</Button>}
      </>}
  </section>
}

export function TextEditStatistics({ datasetId }: { datasetId: string }) {
  const project = useProject()
  const members = useAssignmentMembers(project.id, true)
  const name = (id: string) => project.names.get(id) ?? members.data?.find(m => m.user_id === id)?.email ?? id.slice(0, 8)
  const [from, setFrom] = useState('')
  const [to, setTo] = useState('')
  const [selected, select] = useState('')
  const range = { p_dataset_id: datasetId, p_from: from || undefined, p_to: to || undefined }
  const valid = !from || !to || from <= to
  const query = useQuery({
    queryKey: ['statistics', datasetId, 'text-edit-statistics', range],
    enabled: valid,
    queryFn: async ({ signal }) => {
      const { data, error } = await supabase.rpc('text_edit_statistics', range).abortSignal(signal)
      if (error) throw error
      return data
    },
  })
  return <section className="panel padded" aria-label="Text editing statistics">
    <div className="section-heading">
      <h2>Text editing statistics</h2>
      <div className="flex flex-wrap items-end gap-3 text-sm">
        <label>From<Input type="date" value={from} onChange={e => { setFrom(e.target.value); select('') }} /></label>
        <label>To<Input type="date" value={to} onChange={e => { setTo(e.target.value); select('') }} /></label>
        <Button variant="outline" disabled={!from && !to} onClick={() => { setFrom(''); setTo(''); select('') }}>All time</Button>
      </div>
    </div>
    <p>Checked counts distinct samples checked or saved per reviewer in Vietnam time (UTC+7).
      Select a Text edited count to see the changes.</p>
    {!valid ? <p role="alert">The end date must be on or after the start date.</p>
      : query.isPending ? <Loading /> : query.isError ? <Failure error={query.error} retry={query.refetch} />
      : !query.data.length ? <p>No checks or edits in this period.</p>
      : <>
        <Table aria-label="Text edits by reviewer" className="tabular-nums">
          <TableHeader><TableRow>
            {['Reviewer', 'Checked', 'Text edited', 'Edit rate', 'Total edits'].map(label =>
              <TableHead key={label}>{label}</TableHead>)}
          </TableRow></TableHeader>
          <TableBody>{query.data.map(row => {
            const active = selected === row.reviewer
            return <TableRow key={row.reviewer} className={active ? 'bg-muted' : undefined}>
              <TableCell title={row.reviewer}>{name(row.reviewer)}</TableCell>
              <TableCell>{formatCount(row.checked)}</TableCell>
              <TableCell>{row.text_edited ? <button className="px-2 py-1 text-link underline underline-offset-2"
                aria-label={'Text edits by ' + name(row.reviewer)} aria-expanded={active}
                onClick={() => select(active ? '' : row.reviewer)}>{formatCount(row.text_edited)}</button> : 0}</TableCell>
              <TableCell>{percent(row.text_edited, row.checked)}%</TableCell>
              <TableCell>{formatCount(row.total_edits)}</TableCell>
            </TableRow>
          })}</TableBody>
        </Table>
        <p className="text-sm">Text edited counts each sample once. Total edits counts every save that changed text.
          QC edits count toward the person who applied the change.</p>
        {query.data.some(row => row.reviewer === selected && row.text_edited > 0) &&
          <TextEditHistory range={range} reviewer={selected} name={name(selected)} close={() => select('')} />}
      </>}
  </section>
}

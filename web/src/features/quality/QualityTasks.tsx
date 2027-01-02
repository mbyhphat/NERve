import { useState } from 'react'
import { useMutation, useQueryClient, type InfiniteData } from '@tanstack/react-query'
import { supabase } from '@/lib/supabase/client'
import { formatSupabaseError } from '@/lib/supabase/errors'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Failure, Loading } from '@/components/layout/Feedback'
import { useProjectLabels } from '../projects/queries'
import { useProject } from '../projects/useProject'
import { SampleDialog } from '../review/SampleDialog'
import { sampleNumber, type Draft } from '../review/model'
import { TaggedText } from '../calibration/Comparison'
import { useTasks, type Task, type TaskPage } from './api'

export function QualityTasks({ id, userId, checked, cancelled }: {
  id: string; userId: string; checked: boolean; cancelled: boolean
}) {
  const labels = useProjectLabels(useProject().id)
  const [item, set] = useState<Task>()
  const [filter, search] = useState('')
  const [revisions, showRevisions] = useState(false)
  const query = useTasks(id, revisions ? 'revision' : checked ? 'checked' : 'pending', filter)
  const client = useQueryClient()
  const rows = query.data?.pages.flatMap(page => page.rows) ?? []
  const position = item ? rows.findIndex(row => row.id === item.id) : -1
  const editing = !!item?.checked_at && !item.feedback
  async function adjacent(direction: number) {
    if (!item) return
    if (direction > 0 && position === rows.length - 1 && query.hasNextPage) {
      const next = await query.fetchNextPage({ cancelRefetch: false })
      return next.data?.pages.flatMap(page => page.rows).find(row => row.sample_index > item.sample_index)
    }
    return rows[position + direction]
  }
  const submit = useMutation({
    mutationFn: async ({ body, draft, flag }: { body: Draft; draft?: boolean; flag?: string }) => {
      const { error } = await supabase.rpc('submit_quality_task', {
        p_assignment: id, p_sample: item!.id, p_revision: item!.revision, p_body: body, p_flag: flag, p_draft: !!draft,
        p_edit: editing,
      })
      if (error) throw error
    },
    onSuccess: async (_, { body, draft, flag }) => {
      const next = draft || editing ? undefined : await adjacent(1)
      client.setQueryData<InfiniteData<TaskPage>>(query.queryKey, old => old && ({
        ...old, pages: old.pages.map(page => ({
          ...page, pending: revisions && !draft ? Math.max(0, page.pending - 1) : page.pending,
          rows: page.rows.flatMap(r => r.id !== item?.id ? [r] : draft || editing
            ? [{ ...r, draft: body, revision: r.revision + Number(editing) }] : []),
        })),
      }))
      for (const prefix of ['assignments','statistics','samples']) void client.invalidateQueries({ queryKey: [prefix] })
      if (flag || editing) void client.invalidateQueries({ queryKey: ['quality','batches'] })
      if (editing) void client.invalidateQueries({ queryKey: ['quality','report'] })
      if (!draft && revisions && !next && !query.hasNextPage) showRevisions(false)
      set(next)
    },
    onError: () => { if (editing) void query.refetch() },
  })
  if (labels.error) return <Failure error={labels.error} retry={labels.refetch} />
  const pending = query.data?.pages[0].pending ?? 0
  const original = item?.source
  return <>
    <div className="flex flex-wrap gap-3">
      <Input className="max-w-sm" placeholder="Search number, ID or text" value={filter} onChange={e => search(e.target.value)} />
      {(!!pending || revisions) && <Button variant="outline" aria-pressed={revisions} onClick={() => showRevisions(!revisions)}>Needs revision ({pending})</Button>}
    </div>
    {query.error && <Failure error={query.error} retry={query.refetch} />}
    {(query.isPending || !labels.data) && <Loading />}
    {query.isSuccess && !rows.length && !query.hasNextPage && <p>No matching samples.</p>}
    {labels.data && rows.map(r => r.checked_at && !r.feedback ? <div key={r.id} className="panel padded flex flex-wrap items-start gap-3">
      <details className="min-w-40 flex-1">
        <summary>{sampleNumber(r.sample_index)} · Your submission</summary>
        {r.draft && <TaggedText text={r.draft.text} tags={r.draft.annotations} />}
      </details>
      {r.can_edit && !cancelled ? <Button size="sm" variant="outline" onClick={() => { submit.reset(); set(r) }}>Edit submission</Button>
        : <span className="text-sm text-muted-foreground">Read only</span>}
    </div> : <button className="list-row w-full text-left" key={r.id} onClick={() => { submit.reset(); set(r) }}>
      <strong>{sampleNumber(r.sample_index)}</strong><span className="truncate">{r.source.text.slice(0,160)}</span>
      {r.feedback ? 'Revise' : r.draft ? 'Draft' : 'Open'}
    </button>)}
    {query.hasNextPage && <Button variant="outline" disabled={query.isFetching} onClick={() => void query.fetchNextPage()}>Show more</Button>}
    {item && original && labels.data && <SampleDialog key={'dialog-'+item.id} userId={userId} labels={labels.data}
      sample={{ ...(item.draft ?? original), sample_index: item.sample_index, language: item.language, review_status: 'pending' }}
      calibration={{ original, action: editing ? 'Save changes' : item.feedback ? 'Resubmit' : 'Check & next',
        requireChanges: editing, notice: item.feedback || 'Private submission',
        error: submit.error ? formatSupabaseError(submit.error) : '', busy: submit.isPending || query.isFetchingNextPage,
        close: () => set(undefined), move: async d => { if (!editing) set(await adjacent(d) ?? item) },
        complete: body => submit.mutate({ body }),
        saveDraft: editing ? undefined : body => submit.mutate({ body, draft: true }),
        flag: editing ? undefined : (body, flag) => submit.mutate({ body, flag }) }} />}
  </>
}

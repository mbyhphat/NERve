import { useState } from 'react'
import { useMutation, useQueryClient } from '@tanstack/react-query'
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
import { useTasks, type Task } from './api'

export function QualityTasks({ id, userId, checked }: { id: string; userId: string; checked: boolean }) {
  const query = useTasks(id)
  const labels = useProjectLabels(useProject().id)
  const [item, set] = useState<Task>()
  const [filter, search] = useState('')
  const [limit, more] = useState(50)
  const [revisions, showRevisions] = useState(false)
  const client = useQueryClient()
  const rows = (query.data ?? []).filter(row => (revisions ? row.feedback : !row.feedback && !!row.checked_at === checked)
    && (!filter || row.id === filter || sampleNumber(row.sample_index).includes(filter) || row.source.text.includes(filter)))
  const position = item ? rows.findIndex(row => row.id === item.id) : -1
  const submit = useMutation({
    mutationFn: async ({ body, draft, flag }: { body: Draft; draft?: boolean; flag?: string }) => {
      const { error } = await supabase.rpc('submit_quality_task', {
        p_assignment: id, p_sample: item!.id, p_revision: item!.revision, p_body: body, p_flag: flag, p_draft: !!draft,
      })
      if (error) throw error
    },
    onSuccess: (_, { body, draft, flag }) => {
      client.setQueryData<Task[]>(['quality','tasks',id], old => old?.map(r => r.id !== item?.id ? r : {
        ...r, draft: body, ...(!draft && { revision: r.revision + 1, checked_at: r.checked_at || new Date().toISOString(), feedback: null }),
      }))
      for (const prefix of ['assignments','statistics','samples']) void client.invalidateQueries({ queryKey: [prefix] })
      if (flag) void client.invalidateQueries({ queryKey: ['quality','batches'] })
      if (!draft && revisions && !rows[position+1]) showRevisions(false)
      set(draft ? undefined : rows[position+1])
    },
  })
  if (query.error || labels.error) return <Failure error={query.error || labels.error} retry={() => { void query.refetch(); void labels.refetch() }} />
  if (!query.data || !labels.data) return <Loading />
  const pending = query.data.filter(r => r.feedback).length
  const original = item?.source
  return <>
    <div className="flex flex-wrap gap-3">
      <Input className="max-w-sm" placeholder="Search number, ID or text" value={filter} onChange={e => search(e.target.value)} />
      {!!pending && <Button variant="outline" aria-pressed={revisions} onClick={() => showRevisions(!revisions)}>Needs revision ({pending})</Button>}
    </div>
    {!rows.length && <p>No matching samples.</p>}
    {rows.slice(0,limit).map(r => r.checked_at && !r.feedback ? <details key={r.id} className="panel padded">
      <summary>{sampleNumber(r.sample_index)} · Your submission</summary>
      {r.draft && <TaggedText text={r.draft.text} tags={r.draft.annotations} />}
    </details> : <button className="list-row w-full text-left" key={r.id} onClick={() => { submit.reset(); set(r) }}>
      <strong>{sampleNumber(r.sample_index)}</strong><span className="truncate">{r.source.text.slice(0,160)}</span>
      {r.feedback ? 'Revise' : r.draft ? 'Draft' : 'Open'}
    </button>)}
    {rows.length > limit && <Button variant="outline" onClick={() => more(limit+50)}>Show more</Button>}
    {item && original && <SampleDialog key={item.id} userId={userId} labels={labels.data}
      sample={{ ...(item.draft ?? original), sample_index: item.sample_index, language: item.language, review_status: 'pending' }}
      calibration={{ original, action: item.feedback ? 'Resubmit' : 'Check & next', notice: item.feedback || 'Private submission',
        error: submit.error ? formatSupabaseError(submit.error) : '', busy: submit.isPending,
        close: () => set(undefined), move: d => set(rows[position+d] ?? item),
        complete: body => submit.mutate({ body }), saveDraft: body => submit.mutate({ body, draft: true }),
        flag: (body, flag) => submit.mutate({ body, flag }) }} />}
  </>
}

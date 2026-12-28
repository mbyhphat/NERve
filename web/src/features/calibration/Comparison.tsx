import { Fragment, useRef, useState } from 'react'
import { ArrowDown, ArrowLeft, Check, ChevronLeft, ChevronRight, CircleCheck, Database, LockKeyhole, PencilLine } from 'lucide-react'
import { sameDraft } from '../annotations/editor'
import { Button } from '@/components/ui/button'
import { Textarea } from '@/components/ui/textarea'
import { SampleDialog } from '../review/SampleDialog'
import { ReviewerId } from '../review/ReviewerId'
import { sampleNumber, type Annotation, type Draft } from '../review/model'
import { key, type Row, type Item } from './agreement'

export type DecisionProps = {
  userId: string
  labels: string[]
  editable: boolean
  busy: boolean
  error: string
  reset: () => void
  apply?: (item: Item) => void
  accept?: (item: Item, draft: Draft, note: string) => void
  resolve: (item: Item, draft: Draft, note: string, done?: () => void) => void
}

function TaggedText({ text, tags, common }: { text: string; tags: Annotation[]; common?: Set<string> }) {
  const sorted = [...tags].sort((a, b) => a.start - b.start)
  return <article className="text-lg leading-loose whitespace-pre-wrap wrap-anywhere">
    {sorted.map((tag, i) => <Fragment key={key(tag)}>
      {text.slice(sorted[i - 1]?.end ?? 0, tag.start)}
      {common?.has(key(tag)) ? <span className="text-muted-foreground">{tag.value}</span> :
        <mark className="border-b-2 border-teal-600 bg-teal-50 text-teal-950">{tag.value}
          <sup className="ml-1 text-xs font-semibold text-teal-800">{tag.label}</sup>
        </mark>}
    </Fragment>)}
    {text.slice(sorted.at(-1)?.end ?? 0)}
  </article>
}

function TextChange({ before, after }: { before: string; after: string }) {
  if (before === after) return null
  const a = Array.from(before)
  const b = Array.from(after)
  let start = 0
  let end = 0
  while (start < a.length && a[start] === b[start]) start++
  while (end < Math.min(a.length, b.length) - start && a.at(-1 - end) === b.at(-1 - end)) end++
  return <p className="text-sm wrap-anywhere whitespace-pre-wrap">
    <strong>Text edited</strong> · {start > 16 && '…'}{a.slice(Math.max(0, start - 16), start).join('')}
    <del className="bg-red-100 text-red-900">{a.slice(start, a.length - end).join('')}</del>
    <ins className="bg-green-100 text-green-900">{b.slice(start, b.length - end).join('')}</ins>
    {a.slice(a.length - end, a.length - end + 16).join('')}{end > 16 && '…'}
  </p>
}

export function Comparison({ row, rows, select, userId, labels, editable, busy, error, reset, resolve, apply, accept }: DecisionProps & {
  row: Row; rows: Row[]; select: (index?: number) => void
}) {
  const { item } = row
  const [group, setGroup] = useState(true)
  const [diff, setDiff] = useState(false)
  const [note, setNote] = useState('')
  const [choice, choose] = useState<Draft & { source?: string }>()
  const [editing, edit] = useState(false)
  const [revision, setRevision] = useState<number>()
  const panel = useRef<HTMLElement>(null)
  const answers = useRef<HTMLDivElement>(null)
  const position = rows.indexOf(row)
  const options = group ? row.groups : row.groups.flatMap(g => g.reviewers.map(id => ({ ...g, reviewers: [id] })))
  const original = { text: item.text, annotations: item.original }
  const saved = item.decision && { text: item.decision_text ?? item.text, annotations: item.decision }
  const applied = item.applied_version != null
  const revising = revision !== undefined
  const stale = revising && revision !== item.decision_version
  const canEdit = (editable || !!accept) && !applied
  const composing = canEdit && (!saved || revising)
  const showApply = !applied && (composing ? !!accept : !!saved)
  const final = composing ? choice : saved
  const dirty = composing && (note.trim() !== (item.note ?? '') || !!choice && (!saved || !sameDraft(choice, saved)))
  const common = diff ? row.common : undefined

  function leave(next?: Row) {
    if (!busy && (!dirty || window.confirm('Discard your unsaved decision?'))) select(next?.item.sample_index)
  }

  function answerButton(label: string, answer: Draft, source: string) {
    if (!composing) return null
    const selected = choice?.source === source
    return <Button variant={selected ? 'secondary' : 'outline'} size="sm" aria-pressed={selected}
      disabled={busy || stale} onClick={() => {
        choose({ ...answer, source })
        panel.current?.scrollIntoView({ block: 'nearest' })
      }}>
      {selected && <Check />}Use {label}
    </Button>
  }

  return <section className="@container space-y-4">
    <div className="flex flex-wrap items-center gap-2">
      <Button variant="ghost" size="sm" disabled={busy} onClick={() => leave()}><ArrowLeft />Back to list</Button>
      <h2 className="mr-auto">Sample {sampleNumber(item.sample_index)}</h2>
      <div className="flex items-center gap-3 text-sm">
        <Button variant="outline" size="sm" disabled={busy || !position} onClick={() => leave(rows[position - 1])}>
          <ChevronLeft />Previous
        </Button>
        {position + 1} / {rows.length}
        <Button variant="outline" size="sm" disabled={busy || position === rows.length - 1}
          onClick={() => leave(rows[position + 1])}>Next<ChevronRight /></Button>
      </div>
    </div>
    <div className="flex flex-wrap items-center gap-x-5 gap-y-1 border-y py-3 text-sm">
      <strong className={row.conflicts.length ? 'text-amber-800' : 'text-link'}>{row.conflicts.join(' · ') || 'Agreed'}</strong>
      {row.agreement !== null && <span>{Number((row.agreement * 100).toFixed(1))}% annotation agreement</span>}
      {row.value !== null && <span>{Number((row.value * 100).toFixed(1))}% label + value F1</span>}
      <Button variant="link" size="sm" className="ml-auto @3xl:hidden"
        onClick={() => panel.current?.scrollIntoView()}>Final decision<ArrowDown /></Button>
    </div>

    <div className="grid items-start gap-5 @3xl:grid-cols-[minmax(0,1.15fr)_minmax(0,1fr)]">
      <div ref={answers} className="min-w-0 scroll-mt-4">
        <div className="flex flex-wrap gap-x-4 gap-y-2 pb-3 text-sm">
          <label><input type="checkbox" checked={group} onChange={() => setGroup(!group)} /> Group identical answers</label>
          {!row.different && <label><input type="checkbox" checked={diff} onChange={() => setDiff(!diff)} /> Show differences only</label>}
        </div>
        <div className="divide-y rounded-lg border">
          <div className="space-y-2 bg-muted/60 p-4">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <strong>Original</strong>{answerButton('original', original, 'original')}
            </div>
            <TaggedText text={item.text} tags={item.original} common={row.edited ? undefined : common} />
          </div>
          {options.map(({ text, tags, reviewers }, i) => <div key={reviewers[0]} className="space-y-2 p-4">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <strong>Option {i + 1} <span className="font-normal text-muted-foreground">· {reviewers.length}/{Object.keys(item.answers).length}</span></strong>
              {answerButton('option ' + (i + 1), { text, annotations: tags }, reviewers[0])}
            </div>
            <div className="flex flex-wrap gap-x-3 text-sm text-muted-foreground wrap-anywhere">
              {reviewers.map(id => <ReviewerId key={id} id={id} userId={userId} />)}
            </div>
            <TextChange before={item.text} after={text} />
            <TaggedText text={text} tags={tags} common={common} />
          </div>)}
        </div>
      </div>

      <section ref={panel} aria-label="Final decision" className="min-w-0 scroll-mt-4 rounded-lg border border-t-4 border-t-link
        @3xl:sticky @3xl:top-4">
        <div className="space-y-4 p-4">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <h2 className="text-xl font-semibold">Final decision</h2>
            <span role="status" className={`flex items-center gap-1 text-sm font-semibold ${dirty ? 'text-amber-800' : 'text-link'}`}>
              {applied ? <><LockKeyhole size={16} />Applied to dataset · v{item.applied_version}</>
                : composing ? dirty ? 'Unsaved changes' : revising ? 'Editing' : 'Draft'
                : saved ? <><CircleCheck size={16} />Saved</> : 'No decision'}
            </span>
          </div>
          {final ? <div className="space-y-2 rounded-md bg-teal-50/60 p-3">
            <TextChange before={item.text} after={final.text} />
            <TaggedText text={final.text} tags={final.annotations} />
          </div> : <p>{composing ? 'Choose an answer or edit the original text and tags to create your own version.'
            : 'No final decision yet for this sample.'}</p>}
          {error && !stale && <p role="alert" className="text-destructive">{error}</p>}
          {composing ? <>
            <div className="flex flex-wrap items-center gap-2">
              <Button variant="outline" disabled={busy || stale} onClick={() => edit(true)}>
                <PencilLine />Edit text &amp; tags
              </Button>
              <Button variant="link" size="sm" className="@3xl:hidden" onClick={() => answers.current?.scrollIntoView()}>
                Compare answers
              </Button>
            </div>
            <label className="grid gap-2 text-sm font-medium">Decision note
              <Textarea disabled={busy || stale} value={note} placeholder="Explain the choice for future reviews (optional)"
                onChange={event => setNote(event.target.value)} />
            </label>
            {stale && !busy ? <p role="alert" className="text-destructive">A new version was saved. Cancel to see the latest decision.</p>
              : editable && <p className="text-sm">Save for discussion without changing the dataset.</p>}
            <div className="grid gap-2 @sm:grid-cols-2">
              {editable && <Button variant="outline" disabled={busy || stale || !dirty || !choice} onClick={() => {
                if (choice) resolve(item, choice, note, revising ? () => setRevision(undefined) : undefined)
              }}><Check />{revising ? 'Save changes' : 'Save decision'}</Button>}
              {revising ? <Button variant="outline" disabled={busy} onClick={() => {
                reset()
                setRevision(undefined)
              }}>Cancel</Button> : editable && <Button variant="outline" disabled={busy || !choice} onClick={() => {
                if (!choice) return
                const remaining = [...rows.slice(position + 1), ...rows.slice(0, position)]
                  .find(r => r.groups.length > 1 && !r.item.decision)
                resolve(item, choice, note, () => select(remaining?.item.sample_index))
              }}>Resolve &amp; next<ChevronRight /></Button>}
            </div>
            {editing && <SampleDialog userId={userId} labels={labels}
              sample={{ ...item, ...(choice ?? original), review_status: 'pending' }}
              calibration={{
                action: 'Use edited version', notice: 'Calibration · final decision', original,
                error: '', busy, close: () => edit(false), move: () => {},
                complete: ({ text, annotations }) => { choose({ text, annotations }); edit(false) },
              }} />}
          </> : saved && <>
            <div className="space-y-1 text-sm">
              <strong>Decision note</strong>
              <p className="whitespace-pre-wrap wrap-anywhere">{item.note || 'No note added.'}</p>
            </div>
            {canEdit && <Button disabled={busy} onClick={() => {
              reset()
              choose(saved)
              setNote(item.note ?? '')
              setRevision(item.decision_version)
            }}><PencilLine />Edit decision</Button>}
            {applied && <p className="text-sm">This decision is locked because it was applied to the dataset.</p>}
            {!applied && !canEdit && apply && <p className="text-sm">This round is closed. The decision is locked.</p>}
          </>}
        </div>
        {showApply && apply && <div className="space-y-3 border-t bg-muted/50 p-4">
          {item.current_sample ? <>
            <h3 className="flex items-center gap-2 font-semibold"><Database size={17} />Current dataset · v{item.current_sample.version}</h3>
            <TaggedText text={item.current_sample.text} tags={item.current_sample.annotations} />
            <p className="text-sm">Applying replaces the dataset text and tags, marks the sample completed and locks this decision.</p>
            <Button className="w-full" disabled={busy || stale || !final} onClick={() => {
              if (!window.confirm('Replace dataset sample ' + sampleNumber(item.sample_index) + ' (v' + item.current_sample!.version +
                ') with this decision? This will complete the sample and lock the decision.')) return
              if (composing && choice) accept?.(item, choice, note)
              else apply(item)
            }}><Check />{composing || (!editable && accept) ? 'Accept & Apply' : 'Apply to dataset'}</Button>
          </> : <p>Dataset sample unavailable.</p>}
        </div>}
      </section>
    </div>
  </section>
}

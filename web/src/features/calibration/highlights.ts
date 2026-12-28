import { diffChars } from 'diff'
import type { Annotation } from '../review/model.ts'
import { key } from './agreement.ts'

type Version = { text: string; tags: Annotation[] }
type Range = { start: number; end: number }

export function comparisonHighlights(original: Version, options: Version[]) {
  const removed: Range[] = []
  const common = new Set(original.tags.map(key))
  const versions = options.map(({ text, tags }) => {
    const added: Range[] = []
    const aligned = new Map<string, Annotation>()
    let before = 0
    let after = 0
    let index = 0
    const sorted = [...tags].sort((a, b) => a.start - b.start)
    // Bound work on unrelated long texts. Offsets use UTF-16 units, just like the editor.
    const changes = diffChars(original.text, text, { maxEditLength: 1024 }) ?? [
      { value: original.text, removed: true, added: false }, { value: text, removed: false, added: true },
    ]
    for (const change of changes) {
      const length = change.value.length
      if (change.removed) removed.push({ start: before, end: before + length })
      else if (change.added) added.push({ start: after, end: after + length })
      else {
        // A prefix edit can move a tag without changing its value, boundary or label.
        while (index < sorted.length && sorted[index].start < after + length) {
          const tag = sorted[index++]
          if (tag.start < after || tag.end > after + length) continue
          const shift = before - after
          aligned.set(key({ ...tag, start: tag.start + shift, end: tag.end + shift }), tag)
        }
      }
      if (!change.added) before += length
      if (!change.removed) after += length
    }
    for (const k of common) if (!aligned.has(k)) common.delete(k)
    return { added, aligned }
  })
  return {
    original: { ranges: removed.sort((a, b) => a.start - b.start), common: new Set(original.tags.filter(t => common.has(key(t)))) },
    options: versions.map(({ added, aligned }) => ({
      ranges: added, common: new Set([...common].map(k => aligned.get(k)!)),
    })),
  }
}

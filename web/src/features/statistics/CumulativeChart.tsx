import { useState } from 'react'
import type { ActivityReport } from './activityModel'
import { formatCount } from './model'

const colors = ['#007d78', '#4361ba', '#bc590d', '#8a46ad', '#ba3064', '#55751b', '#176084']

export function CumulativeChart({ report }: { report: ActivityReport }) {
  const { rows, dates } = report
  const [focus, setFocus] = useState('')
  const peak = Math.max(1, ...rows.map(row => row.done))
  const step = Math.ceil(peak / 4)
  const ticks = Math.ceil(peak / step)
  const top = ticks * step
  const x = (i: number) => dates.length === 1 ? 50 : i * 100 / (dates.length - 1)
  const y = (n: number) => 100 - n * 100 / top
  const labels = [...new Set([0, Math.floor(dates.length / 2), dates.length - 1])]
  return <section className="panel padded">
    <h2>Cumulative checks</h2>
    <p>Each line includes checks before {dates[0]}. Select a reviewer to highlight their progress.</p>
    <div className="flex flex-wrap gap-x-5 gap-y-2 text-sm">
      {rows.map((row, i) => <button key={row.id} aria-pressed={row.id === focus}
        className="flex min-w-0 items-center gap-2 py-1 aria-pressed:underline"
        onClick={() => setFocus(focus === row.id ? '' : row.id)}>
        <span className="size-3 shrink-0 rounded-full" style={{ backgroundColor: colors[i % colors.length] }} />
        <span className="truncate">{row.name}</span><strong>{formatCount(row.done)}</strong>
      </button>)}
    </div>
    <div className="pr-6 pt-4 pb-8 pl-14 text-xs text-muted-foreground tabular-nums">
      <div className="relative h-44" role="img" aria-label="Cumulative checks per reviewer">
        {Array.from({ length: ticks + 1 }, (_, i) => <div key={i} className="absolute w-full border-t" style={{ top: y(i * step) + '%' }}>
          <span className="absolute right-full mr-2 -translate-y-1/2">{formatCount(i * step)}</span>
        </div>)}
        {labels.map(i => <span key={i} className="absolute top-full mt-2 -translate-x-1/2"
          style={{ left: x(i) + '%' }}>{dates[i].slice(5).replace('-', '/')}</span>)}
        {dates.length === 1 ? rows.map((row, i) => <span key={row.id}
          className="absolute left-1/2 size-2 -translate-1/2 rounded-full"
          style={{ top: y(row.done) + '%', backgroundColor: colors[i % colors.length], opacity: focus && focus !== row.id ? 0.12 : 1 }} />)
        : <svg viewBox="0 0 100 100" preserveAspectRatio="none" className="absolute size-full overflow-visible">
          {rows.map((row, index) => {
            const points = row.cumulative.map((n, i) => x(i) + ',' + y(n)).join(' ')
            return <polyline key={row.id} fill="none" stroke={colors[index % colors.length]}
              opacity={focus && focus !== row.id ? 0.12 : 1} strokeWidth={row.id === focus ? 3 : 2}
              strokeLinecap="round" vectorEffect="non-scaling-stroke"
              points={points}>
              <title>{row.name} · {formatCount(row.done)}</title>
            </polyline>
          })}
        </svg>}
      </div>
    </div>
  </section>
}

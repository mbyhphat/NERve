import type { Database } from '@/lib/supabase/database.types'

type Activity = Database['public']['Functions']['assignment_daily_activity']['Returns'][number]
type Day = {
  checked?: number; first_check?: string; last_check?: string
  changed?: number; text_edits?: number; revised?: number
  added?: number; removed?: number; edited?: number
}

export const activityTimeZone = 'Asia/Ho_Chi_Minh'
const calendar = new Intl.DateTimeFormat('sv-SE', { timeZone: activityTimeZone })
const clock = new Intl.DateTimeFormat('en-GB', {
  timeZone: activityTimeZone, hour: '2-digit', minute: '2-digit', hourCycle: 'h23',
})

export function activityDate(date = new Date()) {
  return calendar.format(date)
}

export function checkTime(timestamp?: string) {
  return timestamp ? clock.format(new Date(timestamp)) : '—'
}

// Use UTC only for arithmetic on calendar dates, independent of daylight saving.
const dayMs = 86400000
export function offsetDay(day: string, offset: number) {
  return new Date(Date.parse(day) + offset * dayMs).toISOString().slice(0, 10)
}

export function activityDates(from: string, to: string) {
  const length = (Date.parse(to) - Date.parse(from)) / dayMs + 1
  if (!Number.isInteger(length) || length < 1 || length > 366) return []
  return Array.from({ length }, (_, i) => offsetDay(from, i))
}

function series(counts: number[], assigned: number, prior: number) {
  let done = prior
  const cumulative = counts.map(n => {
    done += n
    return done
  })
  const active = counts.filter(Boolean).length
  const total = done - prior
  return { counts, assigned, done, cumulative, total, active, average: active ? total / active : 0 }
}

export function summarizeActivity(data: Activity[], dates: string[], name: (id: string) => string) {
  const sums = dates.map(() => 0)
  let assigned = 0
  let prior = 0
  const rows = data.map(row => {
    assigned += row.assigned
    prior += row.prior_checks
    const days = row.days as Record<string, Day>
    const counts = dates.map((day, i) => {
      const n = days[day]?.checked ?? 0
      sums[i] += n
      return n
    })
    return { id: row.reviewer, name: name(row.reviewer), days, ...series(counts, row.assigned, row.prior_checks) }
  }).sort((a, b) => a.name.localeCompare(b.name))
  return { rows, team: series(sums, assigned, prior), dates }
}

export type ActivityReport = ReturnType<typeof summarizeActivity>

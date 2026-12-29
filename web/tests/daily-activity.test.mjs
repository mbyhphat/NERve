import test from 'node:test'
import assert from 'node:assert/strict'
import { activityDate, activityDates, checkTime, offsetDay, summarizeActivity } from '../src/features/statistics/activityModel.ts'

test('Activity dates and check times roll over at midnight in Vietnam', () => {
  const before = '2026-12-31T16:59:59Z'
  const midnight = '2026-12-31T17:00:00Z'
  assert.equal(activityDate(new Date(before)), '2026-12-31')
  assert.equal(checkTime(before), '23:59')
  assert.equal(activityDate(new Date(midnight)), '2027-01-01')
  assert.equal(checkTime(midnight), '00:00')
})

test('Activity calendar includes both boundaries and rejects invalid or oversized ranges', () => {
  assert.deepEqual(activityDates('2026-01-01', '2026-01-01'), ['2026-01-01'])
  assert.equal(offsetDay('2024-03-01', -1), '2024-02-29')
  assert.equal(activityDates('2026-03-06', '2026-03-12').length, 7)
  assert.deepEqual(activityDates('', '2026-03-12'), [])
  assert.deepEqual(activityDates('2026-03-12', '2026-03-11'), [])
  assert.deepEqual(activityDates('2024-01-01', '2025-01-01'), [])
})

test('Daily checks keep idle reviewers and separate revisions from cumulative progress', () => {
  const dates = activityDates('2026-12-30', '2027-01-01')
  const { rows, team } = summarizeActivity([
    { reviewer: 'B', assigned: 9, prior_checks: 2, days: {} },
    { reviewer: 'A', assigned: 8, prior_checks: 1, days: {
      '2026-12-30': { checked: 2 }, '2026-12-31': { revised: 2 }, '2027-01-01': { checked: 3 },
    } },
  ], dates, id => id)
  assert.equal(rows[0].name, 'A')
  assert.deepEqual(rows[0].cumulative, [3, 3, 6])
  assert.equal(rows[0].average, 2.5)
  assert.equal(rows[1].average, 0)
  assert.deepEqual(team.counts, [2, 0, 3])
  assert.deepEqual(team.cumulative, [5, 5, 8])
  assert.equal(team.assigned, 17)
  assert.equal(team.total, 5)
  assert.equal(team.active, 2)
})

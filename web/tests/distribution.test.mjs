import { test } from 'node:test'
import assert from 'node:assert/strict'
import { distribute, equalCounts, shuffled } from '../src/features/assignments/distribution.ts'

const rows = Array.from({ length: 1677 }, (_, id) => ({ id, tag_count: id < 1470 ? id % 10 + 1 : 0 }))
const tags = group => group.reduce((n, r) => n + r.tag_count, 0)

test('Fold 1 splits into seven distinct queues with the same number of tagged samples', () => {
  const counts = equalCounts(rows.length, 7)
  assert.deepEqual(counts, [240, 240, 240, 240, 239, 239, 239])
  const input = shuffled(rows)
  const plan = distribute(input, counts, true)
  assert.deepEqual(plan.map(g => g.length), counts)
  assert.ok(plan.every(g => g.filter(r => r.tag_count).length === 210))
  assert.deepEqual(new Set(plan.flat()), new Set(rows))
  assert.deepEqual(plan, distribute(input, counts, true))
  assert.ok(Math.max(...plan.map(tags)) - Math.min(...plan.map(tags)) <= 10)
})

test('custom counts are exact, including untagged samples and unbalanced queues', () => {
  const counts = [300, 300, 250, 250, 200, 200, 177]
  assert.deepEqual(distribute(rows, counts, false).flat(), rows)
  const plan = distribute(rows, counts, true)
  assert.deepEqual(plan.map(g => g.length), counts)
  assert.deepEqual(new Set(plan.flat()), new Set(rows))
  assert.deepEqual(distribute(rows.slice(-5), [4, 1], true).map(g => g.length), [4, 1])
  assert.deepEqual(distribute(rows.slice(0, 4), [2, 2], true).map(tags), [5, 5])
  for (const sizes of [[1, 1], [1, 1677], [0, 1677], [-1, 1678], [1.5, 1675.5]]) {
    assert.deepEqual(distribute(rows, sizes, true), [])
  }
})

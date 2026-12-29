import { test } from 'node:test'
import assert from 'node:assert/strict'
import { allocate, defaults } from '../src/features/assignments/cross-distribution.ts'
import { equalCounts } from '../src/features/assignments/distribution.ts'

const team = ['A','B','C','D','E']
const rows = Array.from({length:10000}, (_,i)=>({id:String(i),version:1, tag_count:i%4, language:i%2?'vi':'en'}))
const config = {...defaults, cross:true, audit:true, eligible:team.slice(0,3), mode:'Mixed'}
test('balanced pair quotas, sampling, excluded reviewers, audits and reproducibility',()=>{
  const run = ()=>allocate(rows,team,equalCounts(11000,5),config,true)
  const x=run()
  assert.equal(x.error,'')
  assert.deepEqual(x.plan,run().plan)
  assert.deepEqual(x.groups.map(g=>g.length),Array(5).fill(2200))
  assert.deepEqual([...x.pairs.values()].sort(),[333,333,334])
  assert.equal(x.plan.filter(p=>p.audit).length,500)
  assert.equal(x.plan.filter(p=>p.mode==='Blind').length,200)
  assert.ok(x.plan.filter(p=>p.reviewers.length>1).every(p=>p.reviewers.every(id=>config.eligible.includes(id))))
})
test('custom quotas, 3-way full overlap and infeasible assignments',()=>{
  const run=(counts,c)=>allocate(rows.slice(0,10),team.slice(0,counts.length),counts,{...config,...c},false)
  assert.deepEqual(run([10,10,10],{k:3,amount:100}).cross,[10,10,10])
  assert.equal(run([4,4,4,3],{amount:50}).error,'')
  assert.match(run([2,2,2,9],{amount:50}).error,/quota/)
  assert.match(run([5,6],{eligible:['A']}).error,/participants/)
  assert.match(run([5,6],{k:3}).error,/participants/)
})

import { test } from 'node:test'
import assert from 'node:assert/strict'
import { analyze,bootstrap,nominal,compare } from '../src/features/quality/metrics.ts'

const tag=(start,end,label='P')=>({start,end,label})
const t=tag(0,2)
const item=(a,b,mode='Assisted')=>({ source_text:'An 24',original:[t],mode,reviewers:['a','b'],
  answers:[a,b].map((tags,i)=>({reviewer:i?'b':'a',revision:1,body:{text:'An 24',annotations:tags}}))})
const members=['a','b']
test('nominal reliability against krippendorff 0.53333, variable panels and zero variation',()=>{
  const r=nominal([['0','0'],['1','0'],['1','1'],['1','1']])
  assert.equal(r.alpha, 0.5333333333333333)
  assert.equal(r.cohen,.5)
  assert.ok(Math.abs(r.fleiss-7/15)<1e-10)
  assert.equal(nominal([['x','x']]).alpha,null)
  assert.equal(nominal([['a','a','b'],['a','b']]).fleiss,null)
  assert.equal(nominal([['a'],['x','y']]).units,1)
})
test('strict pooled micro, exact empty, macro and one-to-one overlap',()=>{
  assert.equal(compare([tag(0,4)],[tag(0,2),tag(2,4)]).relaxed,1)
  const x=analyze([item([t],[t]),item([],[]),item([t],[tag(0,2,'B')])],members)
  assert.equal(x.metrics.strict,.5)
  assert.equal(x.metrics.exact,2/3)
  assert.equal(x.metrics.boundary,1)
  assert.equal(x.metrics.macro,1/3)
  assert.equal(x.metrics.correction,2/3)
  assert.equal(x.confusion['B ↔ P'],1)
  assert.equal(analyze([item([],[])],members).metrics.strict,null)
  assert.equal(analyze([item([t],[t])],members).metrics.correction,null)
  assert.equal(analyze([item([],[],'Blind')],members).metrics.correction,null)
  assert.equal(analyze([item([t],[])],members).metrics.strict,0)
})
test('filters, revisions, text mismatches, unaligned boundaries, reproducibility',()=>{
  const x=item([t],[t])
  x.answers.push({reviewer:'a',revision:2,body:{text:'wrong',annotations:[]}})
  assert.equal(analyze([x],members).metrics.strict,1)
  assert.equal(analyze([x],['a','c']).counts.samples,0)
  x.answers[0].body.text='A'
  assert.equal(analyze([x],members).counts.differentTextPairs,1)
  const y=analyze([item([tag(0,1)],[t]),item([t],[t])],members)
  assert.equal(y.counts.unaligned,1)
  assert.deepEqual(bootstrap(y.units,100,42),bootstrap(y.units,100,42))
  assert.deepEqual(bootstrap(y.units,100,42).strict,{low:0,high:1,valid:100})
})

test('three-person pooled estimates, UTF-16 BIO and filtering down to two raters',()=>{
  const x=item([t],[t])
  x.answers.push({reviewer:'c',revision:1,body:{text:x.source_text,annotations:[]}})
  x.reviewers.push('c')
  const all=analyze([x],x.reviewers)
  assert.equal(all.metrics.strict,.5)
  assert.equal(all.counts.tokens,2)
  assert.equal(all.counts.verificationUnits,1)
  assert.equal(all.pairwise.length,3)
  assert.equal(analyze([x],members).metrics.strict,1)
  const y=item([tag(3,5)],[tag(3,5)],'Blind')
  y.source_text='😀 An'
  for(const a of y.answers) a.body.text=y.source_text
  const tokens=analyze([y],members)
  assert.equal(tokens.counts.tokens,2)
  assert.equal(tokens.metrics.alpha,1)
  assert.equal(tokens.metrics.fleiss,1)
  assert.equal(tokens.metrics.verification,null)
})

test('both deleting a label counts as correction only, not macro support',()=>{
  const x=analyze([item([],[])],members)
  assert.equal(x.metrics.macro,null)
  assert.equal(x.metrics.correction,1)
  assert.equal(x.corrections.Deletion,1)
  assert.equal(x.perLabel[0].correction,1)
  const y=analyze([item([tag(0,2,'B')],[tag(0,1)])],members)
  assert.equal(y.corrections.Relabel,0)
  assert.equal(y.corrections.Resize,0)
  assert.equal(y.metrics.correction,0)
  assert.equal(y.metrics.verification,null)
  assert.equal(y.metrics.multiclass,0)
})

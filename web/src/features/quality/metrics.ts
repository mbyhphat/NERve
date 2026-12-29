import { conflict, key, regions, valueMatches } from '../calibration/agreement.ts'
import type { Annotation, Draft } from '../review/model.ts'
import type { Item } from './api.ts'

type Counts = Map<string, number>
function inc(map: Counts, k: string, by = 1) {
  map.set(k, (map.get(k) ?? 0) + by)
}
function sum(counts: Counts) {
  return [...counts.values()].reduce((s,n) => s+n,0)
}
function reliability() {
  return { totals: new Map<string,number>(), left: new Map<string,number>(), right: new Map<string,number>(),
    units: 0, disagree: 0, size: 0, variable: false }
}
type Reliability = ReturnType<typeof reliability>

// Nominal coincidence counts. Only units with at least two ratings contribute.
function rate(r: Reliability, labels: string[]) {
  const n = labels.length
  if (n<2) return
  r.units++
  if (r.size && r.size!==n) r.variable = true
  r.size = n
  const freq = new Map<string,number>()
  for (const v of labels) { inc(r.totals,v); inc(freq,v) }
  if (n===2) { inc(r.left,labels[0]); inc(r.right,labels[1]) }
  for (const c of freq.values()) r.disagree += c*(n-c)/(n-1)
}
function mergeRating(a: Reliability, b: Reliability) {
  if (!b.units) return
  a.units += b.units
  a.disagree += b.disagree
  a.variable ||= b.variable || (!!a.size && a.size!==b.size)
  a.size = b.size
  for (const k of ['totals','left','right'] as const) for (const [name,n] of b[k]) inc(a[k],name,n)
}
function coefficients(r: Reliability) {
  const n = sum(r.totals)
  const chance = [...r.totals.values()].reduce((s,c) => s+c*(n-c),0)
  const cohen = [...r.left].reduce((s,[v,c]) => s+c*(r.units-(r.right.get(v) ?? 0)),0)
  return {
    alpha: chance ? 1-r.disagree*(n-1)/chance : null,
    fleiss: chance && !r.variable ? 1-r.disagree*n/chance : null,
    cohen: cohen && !r.variable && r.size===2 ? 1-r.disagree*r.units/(2*cohen) : null,
    units: r.units, outside: n ? (r.totals.get('O') ?? 0)/n : null,
  }
}
export function nominal(units: string[][]) {
  const r = reliability()
  units.forEach(labels => rate(r,labels))
  return coefficients(r)
}

// BIO v1: Unicode letter/mark/number runs, then individual non-space symbols.
// Reject a sample for token metrics when a boundary would split a token.
function bio(draft: Draft) {
  const tokens = [...draft.text.matchAll(/[\p{L}\p{M}\p{N}]+|[^\s]/gu)]
  const starts = new Map(tokens.map((t,i) => [t.index,i]))
  const ends = new Map(tokens.map((t,i) => [t.index+t[0].length,i]))
  const labels = tokens.map(() => 'O' as string)
  for (const a of draft.annotations) {
    const first = starts.get(a.start), last = ends.get(a.end)
    if (first===undefined || last===undefined) return null
    for (let i=first;i<=last;i++) labels[i] = (i===first?'B-':'I-')+a.label
  }
  return labels
}
const boundary = (t: Annotation) => t.start+':'+t.end
export function compare(a: Annotation[], b: Annotation[]) {
  // Non-overlapping spans within each submission. Match each span at most once.
  const used = new Set<Annotation>()
  let strict=0, relaxed=0, bounds=0
  for (const x of a) {
    for (const y of b) {
      if (boundary(x)===boundary(y)) {
        bounds++
        if (x.label===y.label) strict++
      }
      if (used.has(y) || x.label!==y.label) continue
      const overlap = Math.min(x.end,y.end)-Math.max(x.start,y.start)
      if (2*overlap >= Math.max(x.end,y.end)-Math.min(x.start,y.start)) {
        used.add(y)
        relaxed++
        break
      }
    }
  }
  return { strict, relaxed, bounds, total:a.length+b.length }
}

function edits(original: Annotation[], answer: Annotation[]) {
  const changes = new Map<string,string>()
  const decisions = new Map<string,string>()
  for (const {a,b} of regions(original,answer)) {
    const kind = !a.length ? 'Addition' : !b.length ? 'Deletion' : a.length>1 || b.length>1 ? 'Split/merge'
      : key(a[0])===key(b[0]) ? 'Keep' : boundary(a[0])===boundary(b[0]) ? 'Relabel'
      : a[0].label===b[0].label ? 'Resize' : 'Mixed'
    for (const x of a) decisions.set(key(x),kind)
    if (kind!=='Keep') changes.set(JSON.stringify([a.map(key),b.map(key)]),kind)
  }
  return { changes, decisions }
}

function stats() {
  return { strict:0, relaxed:0, bounds:0, total:0, values:0, valueTotal:0, comparable:0, different:0,
    corrections:0, edits:0, token:reliability(), verification:reliability(), multi:reliability() }
}
type Stats = ReturnType<typeof stats>
function combine(a: Stats,b: Stats) {
  for (const k of ['strict','relaxed','bounds','total','values','valueTotal','comparable','different','corrections','edits'] as const)
    a[k]+=b[k]
  for (const k of ['token','verification','multi'] as const) mergeRating(a[k],b[k])
}
function ratio(n: number,d: number) { return d ? n/d : null }
function score(s: Stats) {
  const tokens=coefficients(s.token)
  return { strict:ratio(2*s.strict,s.total), relaxed:ratio(2*s.relaxed,s.total), boundary:ratio(2*s.bounds,s.total),
    correction:ratio(2*s.corrections,s.edits), value:ratio(2*s.values,s.valueTotal),
    alpha:tokens.alpha, fleiss:tokens.fleiss, verification:coefficients(s.verification).alpha,
    multiclass:coefficients(s.multi).alpha }
}
type Unit = { stats: Stats; exact: number; stratum: string; index: number; issues: string[] }
function getStats(map: Map<string,Stats>, name: string) {
  if (!map.has(name)) map.set(name,stats())
  return map.get(name)!
}
function addEdits(s: Stats, a: Map<string,string>, b: Map<string,string>, kinds?: Map<string,Stats>) {
  s.edits += a.size+b.size
  for (const [id,kind] of a) {
    if (kinds) getStats(kinds,kind).edits++
    if (b.has(id)) {
      s.corrections++
      if (kinds) getStats(kinds,kind).corrections++
    }
  }
  if (kinds) for (const kind of b.values()) getStats(kinds,kind).edits++
}

export function analyze(items: Item[], members: string[]) {
  const all = stats()
  const pairs = new Map<string,Stats>(), labels = new Map<string,Stats>(), changes = new Map<string,Stats>()
  const issues = new Map<string,number>(), confusion = new Map<string,number>()
  const units: Unit[] = []
  let unaligned=0, exact=0, changedText=0
  for (const item of items) {
    const answers = item.answers.filter(a => a.revision===1 && members.includes(a.reviewer))
      .sort((a,b) => a.reviewer.localeCompare(b.reviewer))
    if (answers.length<2 || answers.length!==item.reviewers.filter(id=>members.includes(id)).length) continue
    const s = stats()
    const errors = new Set<string>()
    const responses = answers.map(({body,reviewer}) => ({
      reviewer, text:body.text, tags:body.annotations, bio:bio(body),
      edits:item.mode==='Assisted' && body.text===item.source_text ? edits(item.original,body.annotations) : null,
    }))
    if (responses.some(r=>r.text!==item.source_text)) changedText++
    const same = responses.every(r=>r.text===responses[0].text)
    if (same && responses.every(r=>r.bio)) {
      responses[0].bio!.forEach((_,i)=>rate(s.token,responses.map(r=>r.bio![i])))
    } else if (same) unaligned++
    for (const tag of item.original) {
      const actions = responses.flatMap(r=>r.edits ? [r.edits.decisions.get(key(tag))!] : [])
      rate(s.multi,actions)
      rate(s.verification,actions.map(x=>x==='Keep'?'Keep':'Change'))
    }
    for (const [i,a] of responses.entries()) for (const b of responses.slice(i+1)) {
      const pair = getStats(pairs,a.reviewer+':'+b.reviewer)
      const p = stats()
      if (a.text!==b.text) {
        errors.add('Different texts')
        p.different++
        p.values=valueMatches(a.tags,b.tags)
        p.valueTotal=a.tags.length+b.tags.length
      } else {
        p.comparable++
        Object.assign(p,compare(a.tags,b.tags))
        if (a.bio && b.bio) a.bio.forEach((x,i)=>rate(p.token,[x,b.bio![i]]))
        if (a.edits && b.edits) {
          addEdits(p,a.edits.changes,b.edits.changes,changes)
          for (const tag of item.original) rate(p.verification,[a,b].map(r=>r.edits!.decisions.get(key(tag))==='Keep'?'Keep':'Change'))
        }
        for (const label of new Set([...a.tags,...b.tags,...(a.edits && b.edits ? item.original : [])].map(t=>t.label))) {
          const left=a.tags.filter(x=>x.label===label),right=b.tags.filter(x=>x.label===label)
          const l=getStats(labels,label)
          const scores=compare(left,right)
          l.total+=scores.total
          l.strict+=scores.strict
          l.relaxed+=scores.relaxed
          if (a.edits && b.edits) {
            const source=item.original.filter(x=>x.label===label)
            addEdits(l,edits(source,left).changes,edits(source,right).changes)
          }
        }
        for (const block of regions(a.tags,b.tags)) {
          if (block.a.length===1 && block.b.length===1 && key(block.a[0])===key(block.b[0])) continue
          const issue=conflict(block.a,block.b)
          errors.add(issue)
          inc(issues,issue)
          if (issue==='Label') inc(confusion,[block.a[0].label,block.b[0].label].sort().join(' ↔ '))
        }
      }
      combine(pair,p)
      // Pool span counts by pair, but reliability units only once per sample.
      for (const k of ['strict','relaxed','bounds','total','values','valueTotal','comparable','different','corrections','edits'] as const) s[k]+=p[k]
    }
    if (!same) inc(issues,'Different texts')
    if (!errors.size) exact++
    combine(all,s)
    units.push({ stats:s, stratum:item.stratum, index:item.sample_index, exact:Number(!errors.size), issues:[...errors] })
  }
  const perLabel=[...labels].map(([label,s])=>({ label,support:s.total,strict:score(s).strict,relaxed:score(s).relaxed,correction:score(s).correction }))
  const supported=perLabel.filter(l=>l.support>0)
  const pairwise=[...pairs].map(([id,s])=>({ id, count:s.comparable+s.different, ...score(s), cohen:coefficients(s.token).cohen }))
  const valid=pairwise.flatMap(p=>p.strict===null?[]:[p.strict])
  const mean=ratio(valid.reduce((a,b)=>a+b,0),valid.length)
  return {
    metrics:{ ...score(all), exact:ratio(exact,units.length),
      macro:ratio(supported.reduce((n,l)=>n+(l.strict ?? 0),0),supported.length), pairMean:mean,
      pairSD:mean===null?null:Math.sqrt(valid.reduce((n,v)=>n+(v-mean)**2,0)/valid.length) },
    counts:{ samples:units.length, excluded:items.length-units.length, changedText, comparablePairs:all.comparable,
      differentTextPairs:all.different, unaligned, tokens:all.token.units, outside:coefficients(all.token).outside,
      verificationUnits:all.verification.units, editEvents:all.edits, entityMentions:all.total },
    units, pairwise, perLabel, issues:Object.fromEntries(issues), confusion:Object.fromEntries(confusion),
    corrections:Object.fromEntries([...changes].map(([k,s])=>[k,score(s).correction])),
  }
}

export type Intervals = Record<string,{ low:number; high:number; valid:number }>
export function bootstrap(units: Unit[], iterations: number, seed: number, stratified=true) {
  const groups = new Map<string, Unit[]>()
  for (const u of units) {
    const key = stratified ? u.stratum : 'all'
    if (!groups.has(key)) groups.set(key,[])
    groups.get(key)!.push(u)
  }
  const samples: Record<string,number[]> = {}
  for (let i=0;i<iterations;i++) {
    const s=stats()
    let exact=0
    for (const group of groups.values()) for (let j=0;j<group.length;j++) {
      seed=(Math.imul(1664525,seed)+1013904223)>>>0
      const u=group[Math.floor(seed*group.length/4294967296)]
      combine(s,u.stats)
      exact+=u.exact
    }
    for (const [name,v] of Object.entries({ ...score(s), exact:ratio(exact,units.length) })) {
      if (v!==null) (samples[name]??=[]).push(v)
    }
  }
  const result: Intervals={}
  for (const [k,arr] of Object.entries(samples)) {
    arr.sort((a,b)=>a-b)
    result[k]={ low:arr[Math.floor(.025*(arr.length-1))],high:arr[Math.ceil(.975*(arr.length-1))],valid:arr.length }
  }
  return result
}

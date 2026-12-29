import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { freshDatabase, sqlFiles } from './database.mjs'

test('Fresh database', async t => {
  const db = await freshDatabase(t)
  for (const { name, url } of await sqlFiles('tests')) {
    await t.test(name, async () => {
      await db.exec(await readFile(url, 'utf8'))
    })
  }
})

test('Upgrade retains existing data, leases, frozen exports and resumable imports', async t => {
  const db = await freshDatabase(t, '20261231')
  const owner = '11111111-1111-1111-1111-111111111111'
  const text = 'Ada 100%_!\\'
  const rows = JSON.stringify([{ language: 'en', source_text: text,
    privacy_mask: [{ start: 0, end: 3, label: 'NAME', value: 'Ada' }] }])
  const scalar = async (sql, args = []) => (await db.query(sql, args)).rows[0].v
  await db.query('insert into auth.users(id) values ($1)', [owner])
  await db.query("select set_config('request.jwt.claim.sub', $1, false)", [owner])
  const project = await scalar("select private.bootstrap_project($1,'Upgrade') v", [owner])
  const start = (name, sha) => scalar('select to_jsonb(begin_dataset_import($1,$2,$3,2)) v', [project,name,sha.repeat(64)])
  const append = (run, offset) => scalar('select to_jsonb(import_sample_batch($1,$2,$3,$4)) v', [run.id,run.file_sha256,offset,rows])
  const run = await start('ready', 'a')
  const partial = await start('partial', 'b')
  const reviewed = await start('reviewed', 'c')
  await append(reviewed, 0)
  await append(reviewed, 1)
  const approved = await scalar('select open_sample($1) v', [reviewed.dataset_id])
  await db.query('select save_sample($1,$2,1,$3,$4)', [approved.id,approved.lock_token,text,JSON.stringify(approved.annotations)])
  await db.query("select manage_sample($1,2,'approve')", [approved.id])
  const completed = await scalar('select open_sample($1) v', [reviewed.dataset_id])
  await db.query("select save_sample($1,$2,1,$3,'[]')", [completed.id,completed.lock_token,text])
  await append(partial, 0)
  await append(run, 0)
  await append(run, 1)
  const dataset = run.dataset_id
  const batch = await scalar("select (create_export_batch($1,'all')).id v", [dataset])
  const open = () => scalar('select open_sample($1) v', [dataset])
  const first = await open()
  await db.query("select save_sample($1,$2,1,'Changed','[]')", [first.id,first.lock_token])
  const second = await open()
  const snapshot = () => scalar(`select jsonb_build_array(
    (select jsonb_agg(s order by dataset_id,sample_index) from public.samples s),
    (select jsonb_agg(e order by id) from audit_events e),
    (select jsonb_agg(e order by sample_index) from read_export_page($1) e),
    dataset_statistics($2), (select jsonb_agg(v) from label_values($2,'NAME') v)) v`, [batch,dataset])
  const before = await snapshot()
  for (const {name,url} of await sqlFiles('migrations')) {
    if (name >= '20261231') await db.exec(await readFile(url, 'utf8'))
  }
  const after = await snapshot()
  // The public view masks the lease token. Its owner can still renew and use the lease.
  before[0].find(s => s.id === second.id).lock_token = null
  assert.deepEqual(after, before)
  assert.equal(await scalar(`select original_text is null and original_annotations is null
    and approved_at is not null and version=3 v from private.samples where id=$1`, [approved.id]), true)
  assert.equal(await scalar(`select original_text is null and original_annotations is not null
    and review_status='completed' and version=2 v from private.samples where id=$1`, [completed.id]), true)
  assert.equal(await scalar(`select original_text is not null and original_annotations is not null
    and lock_token=$2 v from private.samples where id=$1`, [second.id,second.lock_token]), true)
  await db.exec('set role authenticated')
  await db.query('select renew_sample_lock($1,$2)', [second.id,second.lock_token])
  await db.query("select save_sample($1,$2,1,'Other','[]')", [second.id,second.lock_token])
  assert.deepEqual(await scalar("select dataset_statistics($1)->'labels' v",[dataset]), {})
  assert.equal((await append(run, 0)).next_index, 2)
  assert.equal((await append(partial, 1)).next_index, 2)
  assert.deepEqual(await scalar("select dataset_statistics($1)->'labels' v",[partial.dataset_id]), {NAME: 2})
  await db.exec('reset role')
  assert.deepEqual((await snapshot())[2], before[2])
  assert.equal(await scalar('select lock_token is null v from private.samples where id=$1',[second.id]), true)
})

test('The optional seed assigns the first owner only once', async t => {
  const db = await freshDatabase(t)
  const seed = await readFile(new URL('../../supabase/seed.sql', import.meta.url), 'utf8')
  const owner = '11111111-1111-1111-1111-111111111111'
  await db.query('insert into auth.users(id) values ($1)', [owner])
  await db.query("select set_config('workspace.owner_id', $1, false)", [owner])
  await db.exec(seed)
  await db.exec(seed)
  const { rows } = await db.query('select user_id, role from project_members')
  assert.deepEqual(rows, [{ user_id: owner, role: 'owner' }])
})

begin;
do $test$
declare
  admin_id uuid := gen_random_uuid();
  reviewer_id uuid := gen_random_uuid();
  project uuid;
  run public.import_runs;
  ids uuid[];
  stats record;
  event record;
  batch uuid;
begin
  insert into auth.users(id) values (admin_id), (reviewer_id);
  project := private.bootstrap_project(admin_id, 'Team');
  perform set_config('request.jwt.claim.sub', admin_id::text, true);
  set local role authenticated;
  perform set_project_member(project, reviewer_id, 'reviewer');
  run := begin_dataset_import(project, 'Text edits', repeat('a',64), 5);
  perform import_sample_batch(run.id, run.file_sha256, 0, '[
    {"source_text":"A","language":"en","privacy_mask":[]},
    {"source_text":"B","language":"en","privacy_mask":[]},
    {"source_text":"C","language":"en","privacy_mask":[]},
    {"source_text":"D","language":"en","privacy_mask":[]},
    {"source_text":"E","language":"en","privacy_mask":[]}
  ]');
  select array_agg(id order by sample_index) into ids from samples where dataset_id = run.dataset_id;
  assert not exists(select from text_edit_statistics(run.dataset_id));
  perform create_assignment(run.dataset_id, 'Checks', reviewer_id, null, 1, 2);
  reset role;
  update private.assignment_items set checked_at = '2026-12-01 17:00Z' where sample_id = any(ids);
  update private.samples set deleted_at = now() where id = ids[4];
  insert into private.quality_batches(dataset_id, name, config) values (run.dataset_id, 'QC', '{}') returning id into batch;
  insert into private.quality_items(batch,sample,source_version,source_text,original,mode,reviewers,stratum,probability,audit)
    values (batch,ids[5],1,'E','[]','Blind',array[reviewer_id],'x',1,false);
  insert into audit_events(dataset_id,sample_id,actor_id,action,changes,created_at) values
    (run.dataset_id, ids[1], reviewer_id, 'completed', '{"start":0,"removed_text":"A","added_text":"B"}','2026-12-01 17:00Z'),
    (run.dataset_id, ids[1], reviewer_id, 'completed', '{"start":1,"removed_text":"","added_text":"!"}','2026-12-02 17:00Z'),
    (run.dataset_id, ids[3], reviewer_id, 'completed', '{"added":[{"start":0}]}','2026-12-02 16:59Z'),
    (run.dataset_id, ids[1], admin_id, 'approved', '{"start":1,"removed_text":"!","added_text":""}','2026-12-03 17:00Z'),
    (run.dataset_id, ids[2], admin_id, 'approved', '{}','2026-12-03 17:00Z'),
    (run.dataset_id, ids[4], reviewer_id, 'completed', '{"start":1,"added_text":"!"}','2026-12-02 03:00Z'),
    (run.dataset_id, ids[5], reviewer_id, 'completed', '{"start":1,"added_text":"!"}','2026-12-02 03:00Z');
  set local role authenticated;
  select * into strict stats from text_edit_statistics(run.dataset_id) where reviewer = reviewer_id;
  assert stats.checked = 3 and stats.text_edited = 1 and stats.total_edits = 2;
  select * into strict stats from text_edit_statistics(run.dataset_id) where reviewer = admin_id;
  assert stats.checked = 1 and stats.text_edited = 1 and stats.total_edits = 1;
  select * into strict stats from text_edit_statistics(run.dataset_id, '2026-12-02', '2026-12-02');
  assert stats.checked = 3 and stats.text_edited = 1 and stats.total_edits = 1;
  select * into strict event from text_edit_history(run.dataset_id, reviewer_id, '2026-12-02', '2026-12-02');
  assert event.sample_index = 0 and event.removed_text = 'A' and event.added_text = 'B';
  assert (select count(*) = 2 from text_edit_history(run.dataset_id, reviewer_id));
  assert not exists(select from text_edit_history(run.dataset_id, reviewer_id, p_before => event.event_id));
  assert (select removed_text = '!' from text_edit_history(run.dataset_id, admin_id));

  -- The 21st row signals more edits. The next page starts just after row 20.
  reset role;
  insert into audit_events(dataset_id,sample_id,actor_id,action,changes)
    select run.dataset_id, ids[1], reviewer_id, 'completed',
      jsonb_build_object('start', 0, 'removed_text', '', 'added_text', n::text)
    from generate_series(1,20) n;
  set local role authenticated;
  assert (select count(*) = 21 from text_edit_history(run.dataset_id, reviewer_id));
  select * into strict event from text_edit_history(run.dataset_id, reviewer_id) order by event_id desc offset 19 limit 1;
  assert (select array_agg(added_text order by event_id) = array['B','!']
    from text_edit_history(run.dataset_id, reviewer_id, p_before => event.event_id));

  perform set_config('request.jwt.claim.sub', reviewer_id::text, true);
  begin
    perform text_edit_statistics(run.dataset_id);
    raise exception 'reviewer saw statistics';
  exception when raise_exception then assert sqlerrm = 'not_allowed'; end;
  begin
    perform text_edit_history(run.dataset_id, admin_id);
    raise exception 'reviewer saw details';
  exception when raise_exception then assert sqlerrm = 'not_allowed'; end;
end $test$;
rollback;

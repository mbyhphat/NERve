begin;
do $test$
declare
  owner_id uuid := gen_random_uuid();
  member_id uuid := gen_random_uuid();
  viewer_id uuid := gen_random_uuid();
  actor uuid;
  project uuid;
  run public.import_runs;
  batch uuid := gen_random_uuid();
  task uuid;
  other uuid;
  ids uuid[];
  row_data record;
begin
  insert into auth.users(id) values(owner_id),(member_id),(viewer_id);
  project := private.bootstrap_project(owner_id,'Team');
  perform set_config('request.jwt.claim.sub',owner_id::text,true);
  set local role authenticated;
  perform set_project_member(project,member_id,'reviewer');
  perform set_project_member(project,viewer_id,'viewer');
  run := begin_dataset_import(project,'Fold',repeat('a',64),5);
  perform import_sample_batch(run.id,run.file_sha256,0,'[
    {"source_text":"One","language":"en","privacy_mask":[]},
    {"source_text":"Two","language":"en","privacy_mask":[]},
    {"source_text":"Three","language":"en","privacy_mask":[]},
    {"source_text":"Four","language":"en","privacy_mask":[]},
    {"source_text":"Five","language":"en","privacy_mask":[]}
  ]');
  select array_agg(id order by sample_index) into ids from samples where dataset_id=run.dataset_id;
  task := create_assignment(run.dataset_id,'Fold 1',member_id,null,1,3);
  perform create_assignment(run.dataset_id,'Fold 1',owner_id,null,4,4);
  other := create_assignment(run.dataset_id,'Fold 2',member_id,null,5,5);
  reset role;
  update private.assignments set bulk_id=batch where id <> other and dataset_id=run.dataset_id;
  update private.assignment_items set checked_at=case sample_index
    when 0 then '2026-12-01 16:59Z'::timestamptz
    when 1 then '2026-12-01 17:00Z'::timestamptz
    when 2 then '2026-12-03 17:00Z'::timestamptz
    when 4 then '2026-12-02 12:00Z'::timestamptz end
  where sample_id=any(ids);
  insert into public.audit_events(dataset_id,sample_id,actor_id,action,changes,created_at) values
    (run.dataset_id,ids[2],member_id,'completed','{"added":[{"id":"a"}]}','2026-12-01 17:00Z'),
    (run.dataset_id,ids[2],owner_id,'completed','{"added":[{"id":"b"}]}','2026-12-02 17:00Z'),
    (run.dataset_id,ids[3],member_id,'completed','{"added":[{"id":"c"}]}','2026-12-02 17:00Z'),
    (run.dataset_id,ids[2],member_id,'completed','{
      "start":0,"removed_text":"","added_text":"Hi",
      "removed":[{"id":"a","start":1,"label":"A"},{"id":"b","start":2,"label":"B"},{"id":"c"}],
      "added":[{"id":"a","start":3,"label":"A"},{"id":"b","start":4,"label":"C"}]
    }','2026-12-03 16:59Z');
  set local role authenticated;
  select * into strict row_data from assignment_daily_activity(run.dataset_id,'2026-12-02','2026-12-03','Asia/Ho_Chi_Minh',task);
  assert row_data.reviewer=member_id and row_data.assigned=3 and row_data.prior_checks=1;
  assert row_data.days->'2026-12-02' @> '{"checked":1,"added":1,"revised":0}';
  assert (row_data.days->'2026-12-02'->>'first_check')::timestamptz='2026-12-01 17:00Z';
  assert row_data.days->'2026-12-03' = '{"changed":1,"text_edits":1,"revised":1,"added":0,"edited":1,"removed":1}'::jsonb;
  assert not (row_data.days ? '2026-12-04');
  assert (select count(*)=2 and sum(assigned)=4 and bool_or(days='{}')
    from assignment_daily_activity(run.dataset_id,'2026-12-02','2026-12-02','Asia/Ho_Chi_Minh',batch));
  assert (select assigned=4 and days->'2026-12-02'->>'checked'='2'
    from assignment_daily_activity(run.dataset_id,'2026-12-02','2026-12-02','Asia/Ho_Chi_Minh') where reviewer=member_id);
  assert not exists(select from assignment_daily_activity(run.dataset_id,current_date,current_date,'UTC',gen_random_uuid()));
  begin
    perform assignment_daily_activity(run.dataset_id,current_date,current_date-1,'UTC');
    raise exception 'reversed dates accepted';
  exception when raise_exception then assert sqlerrm like 'Choose a valid%'; end;
  foreach actor in array array[member_id,viewer_id] loop
    perform set_config('request.jwt.claim.sub',actor::text,true);
    select * into strict row_data from assignment_daily_summary(run.dataset_id,'2026-12-02','2026-12-03')
      where reviewer=member_id;
    assert row_data.assigned=4 and row_data.prior_checks=1;
    assert row_data.days='{"2026-12-02":{"checked":2}}'::jsonb;
    assert (select assigned=1 and prior_checks=0 and days='{}'::jsonb
      from assignment_daily_summary(run.dataset_id,'2026-12-02','2026-12-03') where reviewer=owner_id);
    begin
      perform assignment_daily_activity(run.dataset_id,current_date,current_date,'UTC',task);
      raise exception 'member saw detailed report';
    exception when raise_exception then assert sqlerrm='not_allowed'; end;
  end loop;
  perform set_config('request.jwt.claim.sub',gen_random_uuid()::text,true);
  begin
    perform assignment_daily_summary(run.dataset_id,current_date,current_date);
    raise exception 'non-member saw summary';
  exception when raise_exception then assert sqlerrm='not_allowed'; end;
end $test$;
rollback;

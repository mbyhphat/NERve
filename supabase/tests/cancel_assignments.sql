begin;
do $test$
declare
  owner_id uuid := gen_random_uuid();
  reviewer uuid := gen_random_uuid();
  admin_id uuid := gen_random_uuid();
  outsider uuid := gen_random_uuid();
  project uuid;
  run public.import_runs;
  ids uuid[];
  task uuid;
  other uuid;
  batch uuid;
  opened jsonb;
  before_check jsonb;
  actor uuid;
begin
  insert into auth.users(id) values(owner_id),(reviewer),(admin_id),(outsider);
  project := private.bootstrap_project(owner_id,'Cancellation');
  perform private.bootstrap_project(outsider,'Elsewhere');
  perform set_config('request.jwt.claim.sub',owner_id::text,true);
  set local role authenticated;
  perform set_project_member(project,reviewer,'reviewer');
  perform set_project_member(project,admin_id,'admin');
  run := begin_dataset_import(project,'Training',repeat('a',64),5);
  perform import_sample_batch(run.id,run.file_sha256,0,'[
    {"source_text":"One","language":"en","privacy_mask":[]},
    {"source_text":"Two","language":"en","privacy_mask":[]},
    {"source_text":"Three","language":"en","privacy_mask":[]},
    {"source_text":"Four","language":"en","privacy_mask":[]},
    {"source_text":"Five","language":"en","privacy_mask":[]}
  ]');
  select array_agg(id order by sample_index) into ids from samples where dataset_id=run.dataset_id;
  task := create_assignment(run.dataset_id,'First pass',reviewer,'pending',p_sample_ids=>array[ids[1],ids[2],ids[3],ids[5]]);
  perform manage_sample(ids[5],1,'delete');
  other := create_assignment(run.dataset_id,'Independent',owner_id,p_sample_ids=>ids[3:3],p_include_assigned=>true);
  perform open_sample(run.dataset_id,ids[3]);
  perform set_config('request.jwt.claim.sub',reviewer::text,true);
  opened := open_sample(run.dataset_id,ids[1]);
  perform complete_assignment_sample(task,ids[1],1,(opened->>'lock_token')::uuid,'Corrected','[]');
  select jsonb_build_array(text,annotations,version,review_status,completed_at,completed_by)
    into before_check from samples where id=ids[1];
  opened := open_sample(run.dataset_id,ids[2]);
  foreach actor in array array[reviewer,outsider] loop
    perform set_config('request.jwt.claim.sub',actor::text,true);
    begin
      perform cancel_assignment(task);
      raise exception 'unauthorized cancellation';
    exception when raise_exception then assert sqlerrm='not_allowed'; end;
  end loop;
  perform set_config('request.jwt.claim.sub',admin_id::text,true);
  perform cancel_assignment(task);
  assert (select cancelled_at is not null and released=2 and checked=1 and total=1 and not unstarted
    from list_assignments(project) where id=task);
  assert (select jsonb_build_array(text,annotations,version,review_status,completed_at,completed_by)=before_check
    from samples where id=ids[1]);
  assert exists(select from audit_events where sample_id=ids[1] and actor_id=reviewer and action='completed');
  assert (select id=ids[1] from list_assignment_samples(task,true,-1,false,10));
  assert not exists(select from list_assignment_samples(task,false,-1,false,10));
  assert (select id=ids[3] from list_assignment_samples(other,false,-1,false,10));
  assert (select locked_by=owner_id from samples where id=ids[3]);
  assert (select assigned=1 and prior_checks=1 from assignment_daily_activity(
    run.dataset_id,current_date+2,current_date+2,'UTC',task));
  assert (select locked_by is null and review_status='pending' from samples where id=ids[2]);
  assert bulk_assignment_samples(run.dataset_id)->1->'assigned_to'='[]'::jsonb;
  assert bulk_assignment_samples(run.dataset_id)->2->'assigned_to'=jsonb_build_array(owner_id);
  begin
    perform cancel_assignment(task);
    raise exception 'cancelled twice';
  exception when raise_exception then assert sqlerrm like 'No remaining%'; end;
  perform set_config('request.jwt.claim.sub',reviewer::text,true);
  begin
    perform complete_assignment_sample(task,ids[2],1,(opened->>'lock_token')::uuid,'Late','[]');
    raise exception 'checked after cancellation';
  exception when raise_exception then assert sqlerrm='Assignment item unavailable.'; end;
  opened := open_sample(run.dataset_id,ids[1]);
  begin
    perform revise_assignment_sample(task,ids[1],2,(opened->>'lock_token')::uuid,'Late','[]');
    raise exception 'revised after cancellation';
  exception when raise_exception then assert sqlerrm='Assignment cancelled.'; end;
  assert (select text='Corrected' and version=2 from samples where id=ids[1]);
  perform set_config('request.jwt.claim.sub',owner_id::text,true);
  batch := create_bulk_assignment(run.dataset_id,'Replacement',jsonb_build_array(
    jsonb_build_object('id',ids[2],'assignee',admin_id,'version',1),
    jsonb_build_object('id',ids[4],'assignee',owner_id,'version',1)));
  select id into task from list_assignments(project) where bulk_id=batch and assignee=owner_id;
  opened := open_sample(run.dataset_id,ids[4]);
  perform complete_assignment_sample(task,ids[4],1,(opened->>'lock_token')::uuid,'Four','[]');
  begin
    perform cancel_assignment(task);
    raise exception 'cancelled a completed assignment';
  exception when raise_exception then assert sqlerrm like 'No remaining%'; end;
  perform cancel_assignment(batch,true);
  assert (select checked=1 and cancelled_at is null from list_assignments(project) where id=task);
  select id into task from list_assignments(project) where bulk_id=batch and assignee=admin_id;
  assert (select cancelled_at is not null and released=1 and not unstarted from list_assignments(project) where id=task);
  begin
    perform delete_assignment(task);
    raise exception 'deleted cancellation history';
  exception when raise_exception then assert sqlerrm like 'Cannot delete%'; end;
  assert create_assignment(run.dataset_id,'Again',owner_id,'pending',p_sample_ids=>ids[2:2]) is not null;
end $test$;
rollback;

begin;
do $test$
declare
  owner_id uuid := gen_random_uuid();
  reviewer uuid := gen_random_uuid();
  viewer uuid := 'ffffffff-ffff-ffff-ffff-ffffffffffff';
  project uuid;
  run public.import_runs;
  ids uuid[];
  plan jsonb;
  batch uuid;
  preview jsonb;
  task uuid;
  opened jsonb;
begin
  insert into auth.users(id) values(owner_id),(reviewer),(viewer);
  project := private.bootstrap_project(owner_id,'Team');
  perform set_config('request.jwt.claim.sub',owner_id::text,true);
  set local role authenticated;
  perform set_project_member(project,reviewer,'reviewer');
  perform set_project_member(project,viewer,'viewer');
  run := begin_dataset_import(project,'Fold',repeat('a',64),4);
  perform import_sample_batch(run.id,run.file_sha256,0,'[
    {"source_text":"One","language":"en","privacy_mask":[]},
    {"source_text":"An","language":"vi","privacy_mask":[{"label":"NAME","value":"An","start":0,"end":2}]},
    {"source_text":"Three","language":"en","privacy_mask":[]},
    {"source_text":"Four","language":"en","privacy_mask":[]}
  ]');
  select array_agg(id order by sample_index) into ids from samples where dataset_id=run.dataset_id;
  preview := bulk_assignment_samples(run.dataset_id,ids[1:2]);
  assert jsonb_array_length(preview)=2 and preview->1->>'tag_count'='1';
  plan := jsonb_build_array(
    jsonb_build_object('id',ids[1],'assignee',owner_id,'version',1),
    jsonb_build_object('id',ids[2],'assignee',reviewer,'version',1));
  perform set_config('request.jwt.claim.sub',reviewer::text,true);
  begin
    perform bulk_assignment_samples(run.dataset_id);
    raise exception 'reviewer saw preview';
  exception when raise_exception then assert sqlerrm='not_allowed'; end;
  begin
    perform create_bulk_assignment(run.dataset_id,'Unauthorized',plan);
    raise exception 'reviewer created assignments';
  exception when raise_exception then assert sqlerrm='not_allowed'; end;
  perform set_config('request.jwt.claim.sub',owner_id::text,true);
  begin
    perform create_bulk_assignment(run.dataset_id,'Overlap',jsonb_set(plan,'{1,id}',to_jsonb(ids[1])),true,false);
    raise exception 'overlap accepted';
  exception when raise_exception then assert sqlerrm like 'Choose at least%'; end;
  begin
    perform create_bulk_assignment(run.dataset_id,'Invalid member',jsonb_set(plan,'{1,assignee}',to_jsonb(viewer)));
    raise exception 'viewer assigned';
  exception when raise_exception then assert sqlerrm like 'Choose a project member%'; end;
  assert not exists(select from list_assignments(project));
  opened := open_sample(run.dataset_id,ids[1]);
  perform save_sample(ids[1],(opened->>'lock_token')::uuid,1,'One','[]');
  begin
    perform create_bulk_assignment(run.dataset_id,'Stale',plan);
    raise exception 'stale accepted';
  exception when raise_exception then assert sqlerrm like 'Samples changed%'; end;
  plan := jsonb_set(plan,'{0,version}','2');
  begin
    perform create_bulk_assignment(run.dataset_id,'Pending only',plan);
    raise exception 'completed assigned';
  exception when raise_exception then assert sqlerrm like 'Some samples%'; end;
  assert not exists(select from list_assignments(project));
  batch := create_bulk_assignment(run.dataset_id,'Batch',plan,false,true);
  assert (select bool_and(unstarted) from list_assignments(project) where bulk_id=batch);
  perform delete_assignment(batch,true);
  assert not exists(select from list_assignments(project));
  assert (select version=2 and review_status='completed' from samples where id=ids[1]);
  assert exists(select from audit_events where sample_id=ids[1] and action='completed');
  batch := create_bulk_assignment(run.dataset_id,'Batch',plan,false,true);
  assert (select count(*)=2 and sum(total)=2 and sum(checked)=0 from list_assignments(project) where bulk_id=batch);
  preview := bulk_assignment_samples(run.dataset_id);
  assert jsonb_array_length(preview)=4 and preview->0->>'completed'='true';
  assert preview->1->'assigned_to'=jsonb_build_array(reviewer);
  begin
    perform create_bulk_assignment(run.dataset_id,'Again',plan,false,false);
    raise exception 'same person assigned twice';
  exception when raise_exception then assert sqlerrm like 'Some samples%'; end;
  plan := jsonb_set(jsonb_set(plan,'{0,assignee}',to_jsonb(reviewer)),'{1,assignee}',to_jsonb(owner_id));
  begin
    perform create_bulk_assignment(run.dataset_id,'Already assigned',plan,false,true);
    raise exception 'excluded assigned sample';
  exception when raise_exception then assert sqlerrm like 'Some samples%'; end;
  assert (select count(*) from list_assignments(project))=2;
  perform set_config('request.jwt.claim.sub',reviewer::text,true);
  assert (select count(*) from list_assignments(project))=1;
  select id into task from list_assignments(project) where bulk_id=batch;
  begin
    perform delete_assignment(task);
    raise exception 'reviewer deleted an assignment';
  exception when raise_exception then assert sqlerrm='not_allowed'; end;
  begin
    perform delete_assignment(batch,true);
    raise exception 'reviewer deleted a group';
  exception when raise_exception then assert sqlerrm='not_allowed'; end;
  assert (select id=ids[2] from list_assignment_samples(task,false,-1,false,10));
  opened := open_sample(run.dataset_id,ids[2]);
  perform complete_assignment_sample(task,ids[2],1,(opened->>'lock_token')::uuid,'An','[]');
  perform set_config('request.jwt.claim.sub',owner_id::text,true);
  assert (select sum(checked)=1 from list_assignments(project) where bulk_id=batch);
  assert create_bulk_assignment(run.dataset_id,'Batch',jsonb_set(plan,'{1,version}','2'),false,false) <> batch;
  assert (select count(distinct bulk_id) from list_assignments(project))=2;
  begin
    perform delete_assignment(task);
    raise exception 'checked assignment deleted';
  exception when raise_exception then assert sqlerrm like 'Cannot delete%'; end;
  begin
    perform delete_assignment(batch,true);
    raise exception 'partly checked group deleted';
  exception when raise_exception then assert sqlerrm like 'Cannot delete%'; end;
  assert (select count(*)=2 from list_assignments(project) where bulk_id=batch);
  perform delete_assignment((select id from list_assignments(project) where bulk_id=batch and assignee=owner_id));
  assert (select id=task and checked=1 and not unstarted from list_assignments(project) where bulk_id=batch);
  assert (select count(*)=2 from list_assignments(project) where bulk_id<>batch);
  assert create_assignment(run.dataset_id,'Reassigned',owner_id,p_sample_ids=>ids[1:1],p_include_assigned=>true) is not null;
  reset role;
  update public.samples set deleted_at=now() where id=ids[2];
  set local role authenticated;
  assert (select checked=0 and not unstarted from list_assignments(project) where id=task);
  begin
    perform delete_assignment(task);
    raise exception 'soft-deleted sample hid progress';
  exception when raise_exception then assert sqlerrm like 'Cannot delete%'; end;
end $test$;
rollback;

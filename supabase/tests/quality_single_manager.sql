begin;
do $$
declare
  owner_id uuid:=gen_random_uuid(); a uuid:=gen_random_uuid(); b uuid:=gen_random_uuid();
  project uuid; run public.import_runs; ids uuid[]; batch uuid; task uuid; opened jsonb;
  cfg jsonb; plan jsonb; answer jsonb:='{"text":"Test","annotations":[]}';
begin
  insert into auth.users(id) values(owner_id),(a),(b);
  project:=private.bootstrap_project(owner_id,'Single manager');
  perform set_config('request.jwt.claim.sub',owner_id::text,true);
  set local role authenticated;
  perform set_project_member(project,a,'reviewer');
  perform set_project_member(project,b,'reviewer');
  run:=begin_dataset_import(project,'Samples',repeat('a',64),4);
  perform import_sample_batch(run.id,run.file_sha256,0,
    (select jsonb_agg('{"source_text":"Test","language":"en","privacy_mask":[]}'::jsonb) from generate_series(1,4)));
  select array_agg(id order by sample_index) into ids from samples where dataset_id=run.dataset_id;
  cfg:=jsonb_build_object('eligible',array[a,b],'k',2,'managers',array[owner_id],
    'audit',false,'cross',true,'mode','Assisted','shared',1);
  select jsonb_agg(jsonb_build_object('id',ids[i],'version',1,'probability',0.25,'stratum','x',
    'mode',case when i=1 then 'Assisted' else 'Single' end,'audit',false,
    'reviewers',case when i=1 then array[a,b] when i=4 then array[a] else array[owner_id] end) order by i)
    into plan from generate_series(1,4) i;

  -- An explicit manager list still requires independent coverage on shared and audited work.
  begin
    perform create_quality_batch(run.dataset_id,'Self-audit',cfg||'{"audit":true}',jsonb_set(plan,'{1,audit}','true'));
    raise exception 'allowed self-audit';
  exception when raise_exception then assert sqlerrm like 'Check cross%'; end;
  begin
    perform create_quality_batch(run.dataset_id,'Shared',jsonb_set(cfg,'{eligible}',to_jsonb(array[owner_id,b])),
      jsonb_set(plan,'{0,reviewers}',to_jsonb(array[owner_id,b])));
    raise exception 'allowed a shared sample without independent coverage';
  exception when raise_exception then assert sqlerrm like 'Check cross%'; end;

  batch:=create_quality_batch(run.dataset_id,'Open pool',
    cfg||jsonb_build_object('managers','[]'::jsonb,'eligible',array[a,b,owner_id],'audit',true),
    jsonb_set(plan,'{3,audit}','true'));
  perform set_project_member(project,a,'viewer');
  begin
    perform reassign_quality(batch,ids[1],1,a,owner_id);
    raise exception 'reassigned shared work without independent coverage';
  exception when raise_exception then assert sqlerrm like 'Choose another eligible%'; end;
  begin
    perform reassign_quality(batch,ids[4],1,a,owner_id);
    raise exception 'reassigned an audit to the only manager';
  exception when raise_exception then assert sqlerrm like 'Choose another eligible%'; end;
  perform set_project_member(project,a,'reviewer');
  perform delete_assignment(batch,true);
  batch:=create_quality_batch(run.dataset_id,'Selected manager',cfg,plan);
  select id into task from list_assignments(project) where assignee=owner_id;
  perform submit_quality_task(task,ids[2],0,answer);
  assert exists(select from samples where id=ids[2] and review_status='completed'
    and completed_by=owner_id and approved_at is null);
  perform submit_quality_task(task,ids[2],1,'{"text":"Revised","annotations":[]}',p_edit=>true);
  assert exists(select from samples where id=ids[2] and text='Revised' and version=3 and approved_at is null);
  perform set_project_member(project,a,'viewer');
  perform reassign_quality(batch,ids[4],1,a,owner_id);
  perform submit_quality_task(task,ids[4],0,answer);
  assert (create_export_batch(run.dataset_id,'qc_ready')).sample_count=2;

  perform submit_quality_task(task,ids[3],0,answer,'Needs another opinion');
  assert quality_report(batch,-1,'queue')->0->>'state'='review';
  assert (quality_batches(project)->0->>'uncovered')::integer=1;
  assert (quality_batches(project)->0->>'pending')::integer=0;
  begin
    perform decide_quality(batch,ids[3],2,'approve',answer);
    raise exception 'allowed self-approval';
  exception when raise_exception then assert sqlerrm='not_allowed'; end;
  assert (create_export_batch(run.dataset_id,'qc_ready')).sample_count=2;
  begin
    perform add_quality_manager(batch,b);
    raise exception 'added non-manager';
  exception when raise_exception then assert sqlerrm like 'Choose an independent%'; end;
  perform quality_access(project,b,true);
  perform set_config('request.jwt.claim.sub',b::text,true);
  assert quality_batches(project)='[]'::jsonb;
  begin
    perform add_quality_manager(batch,b);
    raise exception 'manager granted own access';
  exception when raise_exception then assert sqlerrm='not_allowed'; end;
  perform set_config('request.jwt.claim.sub',owner_id::text,true);
  perform add_quality_manager(batch,b);
  assert (quality_batches(project)->0->>'uncovered')::integer=0;
  assert (quality_batches(project)->0->>'pending')::integer=0;
  perform set_config('request.jwt.claim.sub',b::text,true);
  assert (quality_batches(project)->0->>'pending')::integer=1;
  perform decide_quality(batch,ids[3],2,'approve',answer);
  assert exists(select from samples where id=ids[3] and approved_by=b and completed_by=owner_id);
  perform set_config('request.jwt.claim.sub',owner_id::text,true);
  assert (create_export_batch(run.dataset_id,'qc_ready')).sample_count=3;
  opened:=open_sample(run.dataset_id,ids[2]);
  begin
    perform submit_quality_task(task,ids[2],2,answer,p_edit=>true);
    raise exception 'overwrote a locked sample';
  exception when raise_exception then assert sqlerrm='sample_unavailable'; end;
  perform save_sample(ids[2],(opened->>'lock_token')::uuid,3,'Newer version','[]');
  assert (quality_tasks(task)->0->>'can_edit')::boolean is false;
  begin
    perform submit_quality_task(task,ids[2],2,answer,p_edit=>true);
    raise exception 'overwrote a newer dataset version';
  exception when raise_exception then assert sqlerrm='sample_unavailable'; end;
end $$;
rollback;

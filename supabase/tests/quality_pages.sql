begin;
do $$
declare
  owner_id uuid:=gen_random_uuid(); a uuid:=gen_random_uuid(); b uuid:=gen_random_uuid();
  project uuid; run public.import_runs; batch uuid; task uuid; plan jsonb; page jsonb; sid uuid;
  answer jsonb:='{"text":"Line 51","annotations":[]}';
begin
  insert into auth.users(id) values(owner_id),(a),(b);
  project:=private.bootstrap_project(owner_id,'Pages');
  perform set_config('request.jwt.claim.sub',owner_id::text,true);
  set local role authenticated;
  perform set_project_member(project,a,'reviewer');
  perform set_project_member(project,b,'reviewer');
  run:=begin_dataset_import(project,'Samples',repeat('c',64),53);
  perform import_sample_batch(run.id,run.file_sha256,0,
    (select jsonb_agg(jsonb_build_object('source_text','Line '||i,'language','en','privacy_mask','[]'::jsonb)
      order by i) from generate_series(1,53) i));
  select jsonb_agg(jsonb_build_object('id',id,'version',1,'probability',1,'stratum','x',
    'mode','Single','audit',true,'reviewers',case when sample_index=52 then array[b] else array[a] end))
    into plan from public.samples where dataset_id=run.dataset_id;
  batch:=create_quality_batch(run.dataset_id,'Audit',
    jsonb_build_object('eligible',array[a,b],'k',2,'managers',array[owner_id],
      'audit',true,'cross',false,'mode','Assisted','shared',0),plan);
  select id into task from list_assignments(project) where assignee=a;
  perform set_config('request.jwt.claim.sub',a::text,true);
  page:=quality_task_page(task,-1,'pending','')->'rows';
  assert jsonb_array_length(page)=51 and page->49->>'sample_index'='49';
  page:=quality_task_page(task,49,'pending','')->'rows';
  assert jsonb_array_length(page)=2 and page->0->>'sample_index'='50';
  sid:=(page->0->>'id')::uuid;
  assert quality_task_page(task,-1,'pending','Line 51')->'rows'=jsonb_build_array(page->0);
  perform submit_quality_task(task,sid,0,answer);
  assert quality_task_page(task,-1,'checked','')->'rows'->0->>'id'=sid::text;
  assert quality_task_page(task,49,'pending','')->'rows'=jsonb_build_array(page->1);
  perform set_config('request.jwt.claim.sub',owner_id::text,true);
  perform decide_quality(batch,sid,2,'approve',answer);
  assert quality_audit(batch)->'reviewers'->(a::text) @> '{"submitted":1,"audited":1,"passed":1}'::jsonb;
  assert quality_audit(batch) @> '{"approved":1,"different":0,"sampled":1}'::jsonb;
end $$;
rollback;

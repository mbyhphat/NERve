begin;
do $$
declare
  owner_id uuid:=gen_random_uuid();
  project uuid;
  run public.import_runs;
  frozen public.export_batches;
  input jsonb:='[{"source_text":"Ada_%!","language":"en","privacy_mask":[
    {"label":"NAME","value":"Ada","start":0,"end":3}]},
    {"source_text":"AdaXX!","language":"en","privacy_mask":[]}]';
  sid uuid;
  source jsonb;
  session jsonb;
begin
  insert into auth.users(id) values(owner_id);
  project:=private.bootstrap_project(owner_id,'Storage');
  perform set_config('request.jwt.claim.sub',owner_id::text,true);
  run:=begin_dataset_import(project,'sample',repeat('e',64),2);
  perform import_sample_batch(run.id,run.file_sha256,0,input);
  select id,annotations into sid,source from private.samples where dataset_id=run.dataset_id and sample_index=0;
  assert not exists(select from private.samples where dataset_id=run.dataset_id
    and (original_text is not null or original_annotations is not null));
  assert not has_column_privilege('authenticated','private.samples','lock_token','SELECT');
  assert not has_table_privilege('authenticated','private.dataset_labels','SELECT');
  set local role authenticated;
  assert (select original_text='Ada_%!' and original_annotations=source from samples where id=sid);
  assert (select count(*) from list_samples(run.dataset_id,p_search=>'aDA_%!'))=1;
  assert (select count(*) from list_samples(run.dataset_id,p_search=>'%'))=1;
  assert (select count(*) from list_samples(run.dataset_id,p_search=>'_'))=1;
  assert (select count(*) from search_id_samples(run.dataset_id,'{}',array[0,1],p_search=>'_%!'))=1;
  frozen:=create_export_batch(run.dataset_id,'all');
  session:=open_sample(run.dataset_id,sid);
  perform save_sample(sid,(session->>'lock_token')::uuid,1,'Ada longer',source);
  assert (select original_text='Ada_%!' and original_annotations=source from samples where id=sid);
  assert dataset_statistics(run.dataset_id)->'labels'='{"NAME":1}'::jsonb;
  session:=open_sample(run.dataset_id,sid);
  perform save_sample(sid,(session->>'lock_token')::uuid,2,'Ada_%!','[]');
  assert dataset_statistics(run.dataset_id)->'labels'='{}'::jsonb;
  assert (select original_text='Ada_%!' and original_annotations=source and annotations='[]' from samples where id=sid);
  perform import_sample_batch(run.id,run.file_sha256,0,input);
  perform manage_sample(sid,3,'delete');
  assert (select jsonb_agg(payload order by sample_index) from read_export_page(frozen.id))=input;
  reset role;
  assert (select original_text is null and original_annotations=source from private.samples where id=sid);
  perform delete_dataset(run.dataset_id);
  assert not exists(select from private.dataset_labels where dataset_id=run.dataset_id);
end $$;
rollback;

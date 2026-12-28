begin;
do $test$
declare
  owner_id uuid := gen_random_uuid();
  admin_id uuid := gen_random_uuid();
  delegate uuid := gen_random_uuid();
  viewer uuid := gen_random_uuid();
  project uuid;
  run public.import_runs;
  rid uuid;
  other_round uuid;
  current_round uuid;
  members uuid[] := array[owner_id,admin_id];
  sid uuid;
  v integer;
  tags jsonb := '[{"start":0,"end":2,"value":"Bo","label":"NAME"}]';
begin
  insert into auth.users(id) values(owner_id),(admin_id),(delegate),(viewer);
  project := private.bootstrap_project(owner_id,'Accept and apply');
  perform set_config('request.jwt.claim.sub',owner_id::text,true);
  set local role authenticated;
  perform set_project_member(project,admin_id,'admin');
  perform set_project_member(project,delegate,'reviewer');
  perform set_project_member(project,viewer,'viewer');
  perform add_project_labels(project,array['NAME']);
  run := begin_dataset_import(project,'training',repeat('c',64),2);
  perform import_sample_batch(run.id,run.file_sha256,0,'[
    {"source_text":"An","language":"vi","privacy_mask":[]},
    {"source_text":"Two","language":"en","privacy_mask":[]}
  ]');
  select id,version into sid,v from samples where dataset_id=run.dataset_id and sample_index=0;
  other_round := configure_calibration(run.dataset_id,'Other','',2,'{}','{0,1}',members,true);
  rid := configure_calibration(run.dataset_id,'Delegated','',2,'{}','{0,1}',members,true);
  perform set_config('request.jwt.claim.sub',admin_id::text,true);
  begin
    perform set_calibration_apply_access(rid,viewer,true);
    raise exception 'granted viewer';
  exception when raise_exception then assert sqlerrm='not_allowed'; end;
  perform set_calibration_apply_access(rid,delegate,true);
  perform set_config('request.jwt.claim.sub',delegate::text,true);
  assert calibration_rounds(project)='[]'::jsonb and calibration_items(rid)='[]'::jsonb;
  begin
    perform save_calibration(rid,0,tags,0,true,'early','Bo',0,v);
    raise exception 'applied during active phase';
  exception when raise_exception then assert sqlerrm='not_allowed'; end;
  foreach current_round in array array[other_round,rid] loop
    perform set_config('request.jwt.claim.sub',owner_id::text,true);
    perform save_calibration(current_round,0,'[]',0);
    perform save_calibration(current_round,1,'[]',0);
    perform advance_calibration(current_round,'submit');
    perform set_config('request.jwt.claim.sub',admin_id::text,true);
    perform save_calibration(current_round,0,'[]',0);
    perform save_calibration(current_round,1,'[]',0);
    perform advance_calibration(current_round,'submit');
    perform advance_calibration(current_round,'discuss');
  end loop;
  perform save_calibration(rid,0,'[]',0,true,'original');
  perform set_config('request.jwt.claim.sub',delegate::text,true);
  assert jsonb_array_length(calibration_rounds(project))=1;
  assert calibration_rounds(project)->0->'apply_reviewers' ? delegate::text;
  assert calibration_items(rid)->0->'current_sample'->>'version'=v::text;
  assert calibration_items(other_round)='[]'::jsonb;
  begin
    perform set_calibration_apply_access(other_round,delegate,true);
    raise exception 'self granted';
  exception when raise_exception then assert sqlerrm='not_allowed'; end;
  begin
    perform save_calibration(other_round,0,tags,0,true,'other','Bo',0,v);
    raise exception 'cross-round permission';
  exception when raise_exception then assert sqlerrm='not_allowed'; end;
  begin
    perform save_calibration(rid,0,tags,0,true,'save only','Bo',1);
    raise exception 'standalone save allowed';
  exception when raise_exception then assert sqlerrm='not_allowed'; end;
  begin
    perform advance_calibration(rid,'close');
    raise exception 'delegate closed round';
  exception when raise_exception then assert sqlerrm='not_allowed'; end;
  begin
    perform save_calibration(rid,0,tags,0,true,'stale dataset','Bo',1,v+1);
    raise exception 'stale dataset accepted';
  exception when raise_exception then assert sqlerrm='stale_version',sqlerrm; end;
  assert calibration_items(rid)->0->>'note'='original';
  assert calibration_items(rid)->0->>'decision_version'='1';
  assert (select text='An' and version=v from samples where id=sid);
  perform set_config('request.jwt.claim.sub',admin_id::text,true);
  perform set_calibration_apply_access(rid,delegate,false);
  perform set_config('request.jwt.claim.sub',delegate::text,true);
  assert calibration_rounds(project)='[]'::jsonb and calibration_items(rid)='[]'::jsonb;
  begin
    perform save_calibration(rid,0,tags,0,true,'revoked','Bo',1,v);
    raise exception 'revoked permission used';
  exception when raise_exception then assert sqlerrm='not_allowed'; end;
  perform set_config('request.jwt.claim.sub',admin_id::text,true);
  perform set_calibration_apply_access(rid,delegate,true);
  perform set_project_member(project,delegate,'viewer');
  perform set_project_member(project,delegate,'reviewer');
  assert not (select value->'apply_reviewers' ? delegate::text
    from jsonb_array_elements(calibration_rounds(project)) where value->>'id'=rid::text);
  perform set_calibration_apply_access(rid,delegate,true);
  perform set_project_member(project,delegate,null);
  perform set_project_member(project,delegate,'reviewer');
  assert not (select value->'apply_reviewers' ? delegate::text
    from jsonb_array_elements(calibration_rounds(project)) where value->>'id'=rid::text);
  perform set_calibration_apply_access(rid,delegate,true);
  perform set_config('request.jwt.claim.sub',delegate::text,true);
  perform save_calibration(rid,0,tags,0,true,'revised','Bo',1,v);
  assert calibration_items(rid)->0->>'applied_by'=delegate::text;
  assert calibration_items(rid)->0->>'decision_version'='2';
  assert (select text='Bo' and version=v+1 and completed_by=delegate and annotations->0->>'label'='NAME'
    from samples where id=sid);
  assert exists(select from audit_events where sample_id=sid and actor_id=delegate);
  perform save_calibration(rid,1,'[]',0,true,'first decision','Three',0,v);
  assert calibration_items(rid)->1->>'applied_by'=delegate::text;
  perform set_config('request.jwt.claim.sub',owner_id::text,true);
  perform advance_calibration(rid,'close');
  perform set_config('request.jwt.claim.sub',delegate::text,true);
  begin
    perform apply_calibration_decision(rid,0,v+1,2);
    raise exception 'delegation survived close';
  exception when raise_exception then assert sqlerrm='not_allowed'; end;
  perform set_config('request.jwt.claim.sub',admin_id::text,true);
  perform save_calibration(other_round,0,'[]',0,true,'admin decision','Four',0,v+1);
  assert (select text='Four' and completed_by=admin_id from samples where id=sid);
  perform save_calibration(other_round,1,'[]',0,true,'saved','Five');
  perform set_calibration_apply_access(other_round,delegate,true);
  perform set_config('request.jwt.claim.sub',delegate::text,true);
  assert apply_calibration_decision(other_round,1,v+1,1)=v+2;
  reset role;
end $test$;
rollback;

-- Existing saved decisions are the first revision. The item RPC already returns all item columns.
alter table private.calibration_items add column decision_version integer not null default 0;
update private.calibration_items set decision_version=1 where decision is not null;

drop function public.save_calibration(uuid,integer,jsonb,integer,boolean,text,text);
create function public.save_calibration(
  p_round uuid, p_index integer, p_annotations jsonb, p_version integer,
  p_decision boolean default false, p_note text default '', p_text text default null,
  p_decision_version integer default 0
) returns jsonb language plpgsql security definer set search_path = pg_catalog as $$
declare
  r private.calibration_rounds;
  item private.calibration_items;
  project uuid;
  tags jsonb;
  edited text;
begin
  -- A submit or phase transition takes an exclusive lock on the same row.
  select * into r from private.calibration_rounds where id=p_round for share;
  if not found or not private.dataset_access(r.dataset_id,'reviewer') then raise exception 'not_allowed'; end if;
  if p_decision is null then raise exception 'not_allowed'; end if;
  if p_decision then
    if r.phase <> 'discussion' or not private.dataset_access(r.dataset_id,'admin') then
      raise exception 'not_allowed';
    end if;
  elsif r.phase <> 'active' or not auth.uid()=any(r.participants) or auth.uid()=any(r.submitted) then
    raise exception 'not_allowed';
  end if;
  select * into item from private.calibration_items where round_id=p_round and sample_index=p_index;
  if not found then raise exception 'invalid_sample'; end if;
  select project_id into project from public.datasets where id=r.dataset_id;
  edited := nullif(p_text,item.text);
  -- Canonical order makes comparison independent of tag creation order and IDs.
  -- Blind answers must not reveal which submitted spans match imported tags.
  select jsonb_agg(coalesce(original,tag) order by (tag->>'start')::integer) into tags
    from jsonb_array_elements(private.normalize_annotations(project,coalesce(edited,item.text),p_annotations,'[]')) tag
    left join jsonb_array_elements(case when r.blind and not p_decision then '[]'::jsonb else item.original end) original
      on original->'start'=tag->'start' and original->'end'=tag->'end' and original->'label'=tag->'label'
      and original->'value'=tag->'value';
  tags := coalesce(tags,'[]');
  if p_decision then
    if item.applied_version is not null then raise exception 'invalid_sample_action'; end if;
    update private.calibration_items
      set decision=tags,decision_text=edited,note=btrim(p_note),decision_version=decision_version+1
      where round_id=p_round and sample_index=p_index and applied_version is null
        and decision_version=p_decision_version;
    if not found then raise exception 'stale_decision'; end if;
  elsif p_version = 0 then
    insert into private.calibration_answers(round_id,sample_index,reviewer,annotations,edited_text)
      values(p_round,p_index,auth.uid(),tags,edited) on conflict do nothing;
  else
    update private.calibration_answers set annotations=tags,edited_text=edited,version=version+1
      where round_id=p_round and sample_index=p_index and reviewer=auth.uid() and version=p_version;
  end if;
  if not found then raise exception 'stale_version'; end if;
  return tags;
end $$;

drop function public.apply_calibration_decision(uuid,integer,integer);
-- Apply only a saved decision, once, against the dataset version previewed by the admin.
create function public.apply_calibration_decision(p_round uuid, p_index integer, p_version integer,
  p_decision_version integer default 1)
returns integer language plpgsql security definer set search_path = pg_catalog as $$
declare
  r private.calibration_rounds;
  item private.calibration_items;
  target public.samples;
  session jsonb;
  tags jsonb;
  saved_version integer;
begin
  select * into r from private.calibration_rounds where id=p_round for share;
  if not found or r.phase not in ('discussion','closed') or not private.dataset_access(r.dataset_id,'admin')
    then raise exception 'not_allowed'; end if;
  select * into item from private.calibration_items where round_id=p_round and sample_index=p_index for update;
  if not found or item.decision is null or item.applied_version is not null then raise exception 'invalid_sample_action'; end if;
  if item.decision_version is distinct from p_decision_version then raise exception 'stale_decision'; end if;
  select * into target from public.samples where dataset_id=r.dataset_id and sample_index=p_index
    and deleted_at is null for update;
  if not found then raise exception 'sample_unavailable'; end if;
  if target.version is distinct from p_version then raise exception 'stale_version'; end if;
  if target.approved_at is not null then raise exception 'sample_approved'; end if;
  if target.locked_until > clock_timestamp() then raise exception 'sample_busy'; end if;

  -- Reuse review validation, provenance and audit history. Only retain IDs of unchanged live spans.
  session := public.open_sample(r.dataset_id,target.id);
  select coalesce(jsonb_agg(tag || case when prior is null then '{}'::jsonb
    else jsonb_build_object('id',prior->'id') end order by (tag->>'start')::integer),'[]') into tags
  from jsonb_array_elements(private.training_row(coalesce(item.decision_text,item.text),
    item.language,item.decision)->'privacy_mask') tag
  left join jsonb_array_elements(target.annotations) prior on prior @> tag;
  saved_version := (public.save_sample(target.id,(session->>'lock_token')::uuid,p_version,
    coalesce(item.decision_text,item.text),tags)->>'version')::integer;
  update private.calibration_items set applied_version=saved_version,applied_by=auth.uid(),applied_at=now()
    where round_id=p_round and sample_index=p_index;
  return saved_version;
end $$;

revoke all on function public.save_calibration(uuid,integer,jsonb,integer,boolean,text,text,integer),
  public.apply_calibration_decision(uuid,integer,integer,integer) from public, anon, authenticated;
grant execute on function public.save_calibration(uuid,integer,jsonb,integer,boolean,text,text,integer),
  public.apply_calibration_decision(uuid,integer,integer,integer) to authenticated;

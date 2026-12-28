create table private.calibration_apply_access (
  round_id uuid references private.calibration_rounds on delete cascade,
  project_id uuid not null,
  reviewer uuid not null,
  primary key (round_id,reviewer),
  foreign key (project_id,reviewer) references public.project_members(project_id,user_id) on delete cascade
);
revoke all on private.calibration_apply_access from public, anon, authenticated;

-- A role change ends the grant, even if the user later becomes a reviewer again.
create function private.clear_calibration_apply_access()
returns trigger language plpgsql security definer set search_path = pg_catalog as $$
begin
  delete from private.calibration_apply_access where project_id=old.project_id and reviewer=old.user_id;
  return new;
end $$;
revoke all on function private.clear_calibration_apply_access() from public, anon, authenticated;
create trigger clear_calibration_apply_access after update of role on public.project_members
  for each row when (old.role is distinct from new.role) execute function private.clear_calibration_apply_access();

create function public.set_calibration_apply_access(p_round uuid,p_reviewer uuid,p_enabled boolean)
returns void language plpgsql security definer set search_path = pg_catalog as $$
declare
  project uuid;
begin
  -- Serialize permission changes with submissions, decisions and phase transitions.
  select d.project_id into project from private.calibration_rounds r join public.datasets d on d.id=r.dataset_id
    where r.id=p_round and r.phase in ('active','discussion') and private.dataset_access(r.dataset_id,'admin')
    for update of r;
  if not found or p_enabled is null then raise exception 'not_allowed'; end if;
  if p_enabled then
    perform 1 from public.project_members where project_id=project and user_id=p_reviewer and role='reviewer' for share;
    if not found then raise exception 'not_allowed'; end if;
    insert into private.calibration_apply_access(round_id,project_id,reviewer)
      values(p_round,project,p_reviewer) on conflict do nothing;
  else
    delete from private.calibration_apply_access where round_id=p_round and reviewer=p_reviewer;
  end if;
end $$;
revoke all on function public.set_calibration_apply_access(uuid,uuid,boolean) from public, anon, authenticated;
grant execute on function public.set_calibration_apply_access(uuid,uuid,boolean) to authenticated;

create function private.can_apply_calibration(r private.calibration_rounds)
returns boolean language sql stable set search_path = pg_catalog as $$
  select (r.phase in ('discussion','closed') and private.dataset_access(r.dataset_id,'admin'))
    or (r.phase='discussion' and private.dataset_access(r.dataset_id,'reviewer')
      and exists(select from private.calibration_apply_access where round_id=r.id and reviewer=auth.uid()));
$$;
revoke all on function private.can_apply_calibration(private.calibration_rounds) from public, anon, authenticated;

create or replace function public.calibration_rounds(p_project uuid)
returns jsonb language sql stable security definer set search_path = pg_catalog as $$
  select coalesce(jsonb_agg(to_jsonb(r) || jsonb_build_object('dataset',d.name,
    'apply_reviewers', array(select a.reviewer from private.calibration_apply_access a
      where a.round_id=r.id and r.phase in ('active','discussion')
        and (private.has_role(p_project,'admin') or a.reviewer=auth.uid())),
    'labels', case when r.blind and r.phase='active' then '{}'::text[] else r.labels end, 'progress',
    (select jsonb_object_agg(reviewer, n) from (
      select reviewer, count(*) n from private.calibration_answers a
        where a.round_id=r.id group by reviewer
    ) counts)) order by r.created_at desc), '[]')
  from private.calibration_rounds r join public.datasets d on d.id=r.dataset_id
  where d.project_id=p_project and (private.has_role(p_project,'admin') or
    (private.has_role(p_project,'reviewer') and
      (r.phase='closed' or private.can_apply_calibration(r) or (r.phase <> 'draft' and auth.uid()=any(r.participants)))));
$$;

create or replace function public.calibration_items(p_round uuid)
returns jsonb language sql stable security definer set search_path = pg_catalog as $$
  select coalesce(jsonb_agg((to_jsonb(i)-'round_id') || jsonb_build_object(
    'original', case when r.blind and r.phase='active' then '[]'::jsonb else i.original end,
    'current_sample', case when i.applied_version is null and (r.phase='discussion' or i.decision is not null)
        and private.can_apply_calibration(r)
      then (select jsonb_build_object('version',s.version,'text',s.text,'annotations',s.annotations)
        from public.samples s where s.dataset_id=r.dataset_id and s.sample_index=i.sample_index
          and s.deleted_at is null) end,
    'answers',
    coalesce((select jsonb_object_agg(a.reviewer, jsonb_build_object(
      'edited_text',a.edited_text,'annotations',a.annotations,'version',a.version))
      from private.calibration_answers a where a.round_id=r.id and a.sample_index=i.sample_index
      and case when r.phase='active' then a.reviewer=auth.uid()
        else a.reviewer=any(r.submitted) end), '{}')) order by i.sample_index), '[]')
  from private.calibration_rounds r join private.calibration_items i on i.round_id=r.id
  where r.id=p_round and private.dataset_access(r.dataset_id,'reviewer')
    and (r.phase='closed' or auth.uid()=any(r.participants) or
      private.can_apply_calibration(r));
$$;

create or replace function public.apply_calibration_decision(p_round uuid, p_index integer, p_version integer,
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
  if not found or not private.can_apply_calibration(r)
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

-- A supplied dataset version requests one transaction for the decision and the live sample.
drop function public.save_calibration(uuid,integer,jsonb,integer,boolean,text,text,integer);
create function public.save_calibration(
  p_round uuid, p_index integer, p_annotations jsonb, p_version integer,
  p_decision boolean default false, p_note text default '', p_text text default null,
  p_decision_version integer default 0, p_apply_version integer default null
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
  if p_decision is null or (not p_decision and p_apply_version is not null) then raise exception 'not_allowed'; end if;
  if p_decision then
    if r.phase <> 'discussion' or not private.can_apply_calibration(r)
       or (p_apply_version is null and not private.dataset_access(r.dataset_id,'admin')) then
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
    if p_apply_version is not null then
      perform public.apply_calibration_decision(p_round,p_index,p_apply_version,p_decision_version+1);
    end if;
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
revoke all on function public.save_calibration(uuid,integer,jsonb,integer,boolean,text,text,integer,integer)
  from public, anon, authenticated;
grant execute on function public.save_calibration(uuid,integer,jsonb,integer,boolean,text,text,integer,integer)
  to authenticated;

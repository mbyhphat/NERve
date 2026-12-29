-- An unaudited single submission is applied directly unless its author flags it.
-- Keep independent coverage for shared work and scheduled audits, including reassignments.
create or replace function public.create_quality_batch(p_dataset uuid, p_name text, p_config jsonb, p_plan jsonb)
returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare
  project uuid;
  bid uuid;
  eligible uuid[] := array(select jsonb_array_elements_text(p_config->'eligible')::uuid);
  k integer := (p_config->>'k')::integer;
  managers uuid[];
  shared integer;
  n integer;
begin
  if not private.dataset_access(p_dataset,'admin') then raise exception 'not_allowed'; end if;
  select project_id into project from public.datasets where id=p_dataset for update;
  perform 1 from public.project_members where project_id=project for share;
  managers := private.qc_managers(project,p_config);
  if p_config is null or jsonb_typeof(p_config->'cross') is distinct from 'boolean'
    or jsonb_typeof(p_config->'audit') is distinct from 'boolean' or p_config->>'mode' is null
    or cardinality(eligible)<>(select count(distinct id) from unnest(eligible) id)
    or not array(select jsonb_array_elements_text(p_config->'managers')::uuid) <@ managers
    then raise exception 'Invalid QC participants.'; end if;
  if jsonb_typeof(p_plan) is distinct from 'array' or not (p_config ?& array['eligible','k','managers','cross','shared','mode','audit'])
    or k is null or k<2 or jsonb_typeof(p_config->'eligible')<>'array' or jsonb_typeof(p_config->'managers')<>'array'
    then raise exception 'Invalid QC config.'; end if;
  n := jsonb_array_length(p_plan);
  shared := (p_config->>'shared')::integer;
  if n=0 or shared is null or shared not between 0 and n or ((p_config->>'cross')::boolean is distinct from (shared>0))
    or (shared>0 and (cardinality(eligible)<k or p_config->>'mode' not in ('Assisted','Blind','Mixed')))
    then raise exception 'Invalid overlap or participant count.'; end if;
  perform 1 from public.samples s join jsonb_to_recordset(p_plan) p(id uuid,version integer)
    on s.id=p.id and s.version=p.version where s.dataset_id=p_dataset and s.review_status='pending'
    and s.deleted_at is null and (s.locked_until is null or s.locked_until<=clock_timestamp())
    and not exists(select from private.assignment_items i join private.assignments a on a.id=i.assignment_id
      join public.project_members m on m.project_id=project and m.user_id=a.assignee and m.role<='reviewer'
      where i.sample_id=s.id and i.checked_at is null)
    order by s.id for update of s;
  get diagnostics n = row_count;
  if n<>jsonb_array_length(p_plan) then raise exception 'Samples changed or busy. Refresh the preview.'; end if;
  insert into private.quality_batches(dataset_id,name,config) values(p_dataset,btrim(p_name),p_config) returning id into bid;
  insert into private.quality_items(batch,sample,source_version,source_text,original,mode,reviewers,stratum,probability,audit)
    select bid,s.id,s.version,s.text,s.annotations,p.mode,p.reviewers,p.stratum,p.probability,p.audit
    from jsonb_to_recordset(p_plan) p(id uuid,reviewers uuid[],mode text,stratum text, probability numeric,audit boolean)
    join public.samples s on s.id=p.id;
  if (select count(*) from private.quality_items where batch=bid and mode<>'Single')<>shared
    or ((p_config->>'mode')='Mixed' and p_config ? 'blindPercent' and
      (select count(*) from private.quality_items where batch=bid and mode='Blind')<>round(shared*(p_config->>'blindPercent')::numeric/100))
    or ((p_config->>'audit')::boolean and p_config ? 'rate' and
      abs((select count(*) from private.quality_items where batch=bid and audit)-n*(p_config->>'rate')::numeric/100)>=1)
    or exists(select from private.quality_items q where q.batch=bid and (
      cardinality(q.reviewers)<>case when q.mode='Single' then 1 else k end
      or cardinality(q.reviewers)<>(select count(distinct r) from unnest(q.reviewers) r)
      or (q.mode<>'Single' and (not q.reviewers <@ eligible or p_config->>'mode' not in ('Mixed',q.mode)))
      or (q.audit and not (p_config->>'audit')::boolean)
      or ((q.mode<>'Single' or q.audit) and q.reviewers @> managers)
      or exists(select from unnest(q.reviewers) r where not exists(select from public.project_members m
        where m.project_id=project and m.user_id=r and m.role<='reviewer' and (q.mode<>'Blind' or m.role='reviewer')))
      or (q.mode='Blind' and exists(select from private.calibration_items i join private.calibration_rounds c on c.id=i.round_id
        join public.samples s on s.dataset_id=c.dataset_id and s.sample_index=i.sample_index where s.id=q.sample))
    )) then raise exception 'Check cross participants, blind eligibility, independent managers and sample counts.'; end if;
  insert into private.assignments(dataset_id,name,assignee,created_by,bulk_id)
    select distinct p_dataset,btrim(p_name),r,auth.uid(),bid from private.quality_items q,
      unnest(q.reviewers) r where q.batch=bid;
  if (select count(*)<2 or not eligible <@ array_agg(assignee) from private.assignments where bulk_id=bid)
    then raise exception 'Invalid team.'; end if;
  insert into private.assignment_items(assignment_id,sample_id,sample_index)
    select a.id,q.sample,s.sample_index from private.quality_items q join public.samples s on s.id=q.sample
    join private.assignments a on a.bulk_id=q.batch and a.assignee=any(q.reviewers) where q.batch=bid;
  return bid;
end $$;

create or replace function public.reassign_quality(p_batch uuid,p_sample uuid,p_version integer,p_from uuid,p_to uuid default null)
returns void language plpgsql security definer set search_path=pg_catalog as $$
declare b private.quality_batches; q private.quality_items; project uuid; target uuid; replacement uuid[];
begin
  select * into b from private.quality_batches where id=p_batch;
  if not private.dataset_access(b.dataset_id,'admin') then raise exception 'not_allowed'; end if;
  select project_id into project from public.datasets where id=b.dataset_id for update;
  select * into q from private.quality_items where batch=p_batch and sample=p_sample for update;
  if not found or q.version is distinct from p_version or p_from is null or not p_from=any(q.reviewers)
    or exists(select from public.project_members where project_id=project and user_id=p_from and role<='reviewer')
    then raise exception 'Reviewer or task changed.'; end if;
  if q.state='revision' and p_from=any(q.requested) and p_to is null then
    -- A reviewer who has already seen feedback cannot be replaced in the initial panel.
    update private.quality_items set requested=array_remove(requested,p_from),version=version+1,
      state=case when cardinality(requested)=1 then 'resubmitted' else state end
      where batch=p_batch and sample=p_sample;
  else
    replacement:=array_replace(q.reviewers,p_from,p_to);
    select a.id into target from private.assignments a join public.project_members m on m.user_id=a.assignee
      where a.bulk_id=p_batch and a.assignee=p_to and m.project_id=project and m.role<='reviewer'
        and (q.mode<>'Blind' or m.role='reviewer') for share of m;
    if not found or q.state<>'collecting' or p_to=any(q.reviewers)
      or (q.mode<>'Single' and not b.config->'eligible' ? p_to::text)
      or ((q.mode<>'Single' or q.audit or q.flagged) and replacement @> private.qc_managers(project,b.config))
      then raise exception 'Choose another eligible participant with an independent manager.'; end if;
    update private.assignment_items i set assignment_id=target, quality_draft=null from private.assignments a
      where i.assignment_id=a.id and a.bulk_id=p_batch and a.assignee=p_from and i.sample_id=p_sample and i.checked_at is null;
    if not found then raise exception 'Already submitted.'; end if;
    update private.quality_items set reviewers=replacement,version=version+1 where batch=p_batch and sample=p_sample;
  end if;
  insert into private.quality_actions(batch,sample,version,action,details)
    values(p_batch,p_sample,p_version,'reassign',jsonb_build_object('from',p_from,'to',p_to));
end $$;

-- Re-evaluate access after role changes. Uncovered samples are distinct from a manager's own actionable queue.
create or replace function public.quality_batches(p_project uuid) returns jsonb language sql stable security definer set search_path=pg_catalog as $$
  select coalesce(jsonb_agg(to_jsonb(b)||jsonb_build_object('dataset',d.name,
    'orphaned',case when private.has_role(p_project,'admin') then (select coalesce(jsonb_agg(jsonb_build_object(
      'sample',q.sample,'index',s.sample_index,'reviewer',r.id,'version',q.version,'shared',q.mode<>'Single',
      'reviewers',q.reviewers,'revision',q.state='revision')),'[]')
      from private.quality_items q join public.samples s on s.id=q.sample
      cross join lateral unnest(case when q.state='revision' then q.requested else q.reviewers end) r(id)
      where q.batch=b.id and q.state in ('collecting','revision')
      and not exists(select from public.project_members m where m.project_id=p_project and m.user_id=r.id and m.role<='reviewer')
      and (q.state='revision' or not exists(select from private.quality_answers a
        where a.batch=q.batch and a.sample=q.sample and a.reviewer=r.id))) else '[]'::jsonb end,
    'participants',(select array_agg(distinct assignee) from private.assignments where bulk_id=b.id),
    'uncovered',(select count(*) from private.quality_items q
      where q.batch=b.id and q.state in ('review','resubmitted')
        and q.reviewers @> private.qc_managers(p_project,b.config)),
    'pending',(select count(*) from private.quality_items where batch=b.id and state in ('review','resubmitted')
      and auth.uid()=any(private.qc_managers(p_project,b.config)) and not auth.uid()=any(reviewers))) order by b.created_at desc),'[]')
  from private.quality_batches b join public.datasets d on d.id=b.dataset_id
  where d.project_id=p_project and private.has_role(p_project,'reviewer') and
    (private.has_role(p_project,'admin') or auth.uid()=any(private.qc_managers(p_project,b.config)))
$$;

-- A project grant alone does not add anyone to a restricted batch. Require explicit admin selection.
create function public.add_quality_manager(p_batch uuid, p_manager uuid)
returns void language plpgsql security definer set search_path=pg_catalog as $$
declare
  b private.quality_batches;
  project uuid;
begin
  select * into b from private.quality_batches where id=p_batch for update;
  if not found or not private.dataset_access(b.dataset_id,'admin') then raise exception 'not_allowed'; end if;
  select project_id into project from public.datasets where id=b.dataset_id;
  if b.config->'managers'='[]' or p_manager is null
    or not p_manager=any(private.qc_managers(project,'{"managers":[]}'::jsonb))
    or not exists(select from private.quality_items q where q.batch=b.id
      and q.state in ('review','resubmitted') and not p_manager=any(q.reviewers)
      and q.reviewers @> private.qc_managers(project,b.config))
    then raise exception 'Choose an independent project manager for a pending review.'; end if;
  update private.quality_batches set config=jsonb_insert(config,'{managers,-1}',to_jsonb(p_manager),true)
    where id=b.id;
end $$;
revoke all on function public.add_quality_manager(uuid,uuid) from public,anon,authenticated;
grant execute on function public.add_quality_manager(uuid,uuid) to authenticated;

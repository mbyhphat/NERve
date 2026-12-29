alter type public.export_selection add value if not exists 'qc_ready';

create table private.quality_managers (
  project_id uuid, reviewer uuid,
  primary key(project_id,reviewer),
  foreign key(project_id,reviewer) references public.project_members(project_id,user_id) on delete cascade
);
create table private.quality_batches (
  id uuid primary key default gen_random_uuid(),
  dataset_id uuid not null references public.datasets on delete cascade,
  name text not null, config jsonb not null, created_by uuid not null default auth.uid(), created_at timestamptz default now()
);
create index quality_assignments on private.assignments(bulk_id,assignee) where bulk_id is not null;
create table private.quality_items (
  batch uuid references private.quality_batches on delete cascade,
  sample uuid references public.samples on delete cascade,
  source_version integer not null, source_text text not null, original jsonb not null,
  mode text not null check(mode in ('Single','Assisted','Blind')),
  reviewers uuid[] not null, stratum text not null, probability numeric not null check(probability between 0 and 1),
  audit boolean not null, disputed boolean not null default false, flagged boolean not null default false,
  state text not null default 'collecting' check(state in ('collecting','review','revision','resubmitted','applied')),
  requested uuid[] not null default '{}', feedback text, decision jsonb, manager uuid,
  ready_at timestamptz, applied_at timestamptz, applied_version integer, version integer not null default 1,
  primary key(batch,sample)
);
create unique index quality_active on private.quality_items(sample) where state <> 'applied';
create index quality_sample_versions on private.quality_items(sample,applied_version);
create table private.quality_answers (
  batch uuid, sample uuid, reviewer uuid, revision integer,
  body jsonb not null, flag text, submitted_at timestamptz not null default now(),
  primary key(batch,sample,reviewer,revision),
  foreign key(batch,sample) references private.quality_items on delete cascade
);
create table private.quality_actions (
  batch uuid, sample uuid, version integer, actor uuid default auth.uid(),
  action text not null, details jsonb not null, created_at timestamptz default now(),
  primary key(batch,sample,version),
  foreign key(batch,sample) references private.quality_items on delete cascade
);
alter table private.assignment_items add column quality_draft jsonb;
revoke all on private.quality_managers, private.quality_batches, private.quality_items,
 private.quality_answers, private.quality_actions from public,anon,authenticated;

create function private.qc_role_change() returns trigger language plpgsql security definer set search_path=pg_catalog as $$
begin
  delete from private.quality_managers where project_id=old.project_id and reviewer=old.user_id;
  return new;
end $$;
create trigger qc_role_change after update of role on public.project_members
 for each row when (old.role is distinct from new.role) execute function private.qc_role_change();

create function public.quality_access(p_project uuid, p_reviewer uuid default null, p_enable boolean default null)
returns uuid[] language plpgsql security definer set search_path=pg_catalog as $$
begin
  if not private.has_role(p_project,'reviewer') then return '{}'; end if;
  if p_reviewer is not null then
    if not private.has_role(p_project,'admin') then raise exception 'not_allowed'; end if;
    if p_enable then
      perform 1 from public.project_members where project_id=p_project and user_id=p_reviewer and role='reviewer' for share;
      if not found then raise exception 'Reviewer unavailable.'; end if;
      insert into private.quality_managers values(p_project,p_reviewer) on conflict do nothing;
    else
      delete from private.quality_managers where project_id=p_project and reviewer=p_reviewer;
    end if;
  end if;
  return array(select reviewer from private.quality_managers
    where project_id=p_project and (private.has_role(p_project,'admin') or reviewer=auth.uid()));
end $$;

create function private.qc_managers(project uuid, config jsonb)
returns uuid[] stable language sql security definer set search_path=pg_catalog as $$
  select array(select m.user_id from public.project_members m
    left join private.quality_managers g on g.project_id=m.project_id and g.reviewer=m.user_id
    where m.project_id=project and (m.role<='admin' or (m.role='reviewer' and g.reviewer is not null))
    and (config->'managers'='[]' or config->'managers' ? m.user_id::text))
$$;

create function public.create_quality_batch(p_dataset uuid, p_name text, p_config jsonb, p_plan jsonb)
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
      or not exists(select from unnest(managers) u where not u=any(q.reviewers))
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

create function private.qc_reserved(sid uuid) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
  select exists(select from private.quality_items where sample=sid and state<>'applied')
$$;
revoke all on function private.qc_reserved(uuid) from public,anon;
grant execute on function private.qc_reserved(uuid) to authenticated;
create policy reserve_samples on public.samples as restrictive for select to authenticated
 using (not private.qc_reserved(id));
create policy reserve_history on public.audit_events as restrictive for select to authenticated
 using (not private.qc_reserved(sample_id));

create function private.qc_guard() returns trigger language plpgsql security definer set search_path=pg_catalog as $$
begin
  if tg_table_name='calibration_items' then
    perform 1 from public.samples s join private.calibration_rounds c on c.dataset_id=s.dataset_id
      where c.id=new.round_id and s.sample_index=new.sample_index for share of s;
    if exists(select from private.quality_items q join private.quality_batches b on b.id=q.batch
       join private.calibration_rounds c on c.dataset_id=b.dataset_id join public.samples s on s.id=q.sample
       where c.id=new.round_id and s.sample_index=new.sample_index and q.mode='Blind' and q.state<>'applied')
      then raise exception 'Sample reserved for blind annotation.'; end if;
  elsif tg_table_name='assignment_items' then
    if exists(select from private.quality_items q join private.assignments a on a.id=new.assignment_id
      where q.sample=new.sample_id and q.state<>'applied' and a.bulk_id is distinct from q.batch)
      then raise exception 'Sample reserved for quality control.'; end if;
  elsif private.qc_reserved(new.id) then raise exception 'sample_unavailable';
  end if;
  return new;
end $$;
create trigger qc_guard before update on public.samples for each row execute function private.qc_guard();
create trigger qc_guard before insert on private.assignment_items for each row execute function private.qc_guard();
create trigger qc_guard before insert on private.calibration_items for each row execute function private.qc_guard();

-- Assignment endpoint exposes only the assignee's own work. No group size, partner or audit flag.
create function public.quality_tasks(p_assignment uuid,p_after integer default -1)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare task private.assignments;
begin
  select * into task from private.assignments where id=p_assignment and assignee=auth.uid()
    and private.dataset_access(dataset_id,'reviewer');
  if not found then raise exception 'not_allowed'; end if;
  return (select coalesce(jsonb_agg(t order by t.sample_index),'[]') from (
    select s.sample_index,s.id,s.language,i.checked_at,coalesce(a.revision,0) revision,
      case when auth.uid()=any(q.requested) then q.feedback end feedback,
      jsonb_build_object('text',q.source_text,'annotations',case when q.mode='Blind' then '[]'::jsonb else q.original end) source,
      coalesce(i.quality_draft,a.body) draft
    from private.assignment_items i join public.samples s on s.id=i.sample_id
    join private.quality_items q on q.batch=task.bulk_id and q.sample=s.id
    left join lateral (select * from private.quality_answers where batch=q.batch and sample=q.sample and reviewer=auth.uid()
      order by revision desc limit 1) a on true
    where i.assignment_id=p_assignment and i.sample_index>p_after and s.deleted_at is null
    order by i.sample_index limit 200) t);
end $$;

create function private.qc_signature(body jsonb) returns jsonb language sql immutable set search_path=pg_catalog as $$
  select jsonb_build_array(body->'text', (select jsonb_agg(jsonb_build_array(x->'start',x->'end',x->'label')
    order by (x->>'start')::integer) from jsonb_array_elements(body->'annotations') x))
$$;

create function private.qc_body(project uuid, body jsonb, prior jsonb)
returns jsonb language sql stable security definer set search_path=pg_catalog as $$
  select jsonb_build_object('text',body->>'text','annotations',private.normalize_annotations(project,body->>'text',
    (select coalesce(jsonb_agg(case when prior @> jsonb_build_array(jsonb_build_object('id',x->>'id'))
      then x else x-'id' end),'[]') from jsonb_array_elements(body->'annotations') x),prior))
$$;

create function private.qc_apply(q private.quality_items, body jsonb, approve boolean)
returns void language plpgsql security definer set search_path=pg_catalog as $$
begin
  update private.quality_items set state='applied',decision=body,applied_at=now(),applied_version=q.source_version+1,
    manager=case when approve then auth.uid() end,version=version+1 where batch=q.batch and sample=q.sample;
  update public.samples set text=body->>'text',annotations=body->'annotations',review_status='completed',
    completed_by=case when cardinality(q.reviewers)=1 then q.reviewers[1] else auth.uid() end,
    completed_at=now(),updated_by=auth.uid(),updated_at=now(),version=version+1,
    approved_by=case when approve then auth.uid() end,approved_at=case when approve then now() end,
    locked_by=null,locked_until=null,lock_token=null
    where id=q.sample and version=q.source_version and deleted_at is null and approved_at is null;
  if not found then raise exception 'stale_version'; end if;
end $$;

create function public.submit_quality_task(p_assignment uuid,p_sample uuid,p_revision integer,p_body jsonb,
 p_flag text default null,p_draft boolean default false)
returns void language plpgsql security definer set search_path=pg_catalog as $$
declare
  q private.quality_items;
  project uuid;
  rev integer;
  body jsonb;
  mismatch boolean;
  flag text:=nullif(btrim(p_flag),'');
begin
  select t.* into q from private.quality_items t join private.assignments a on t.batch=a.bulk_id
    join private.assignment_items i on i.assignment_id=a.id and i.sample_id=t.sample
    where a.id=p_assignment and a.assignee=auth.uid() and t.sample=p_sample and auth.uid()=any(t.reviewers)
      and private.dataset_access(a.dataset_id,'reviewer') for update of t;
  if not found or q.state not in ('collecting','revision') then raise exception 'not_allowed'; end if;
  select coalesce(max(revision),0) into rev from private.quality_answers
    where batch=q.batch and sample=p_sample and reviewer=auth.uid();
  if rev is distinct from p_revision or (rev>0 and not auth.uid()=any(q.requested)) then raise exception 'stale_version'; end if;
  if jsonb_typeof(p_body->'annotations') is distinct from 'array' or length(flag)>2000 then raise exception 'invalid_sample'; end if;
  select d.project_id into project from public.datasets d join private.quality_batches b on b.dataset_id=d.id where b.id=q.batch;
  body:=private.qc_body(project,p_body,case when q.mode='Blind' then '[]'::jsonb else q.original end);
  if p_draft then
    update private.assignment_items set quality_draft=body where assignment_id=p_assignment and sample_id=p_sample;
    return;
  end if;
  insert into private.quality_answers values(q.batch,p_sample,auth.uid(),rev+1,body,flag,now());
  update private.assignment_items set quality_draft=null,checked_at=coalesce(checked_at,now()),checked_version=q.source_version
    where assignment_id=p_assignment and sample_id=p_sample;
  update private.quality_items set requested=array_remove(requested,auth.uid()), flagged=flagged or flag is not null,version=version+1
    where batch=q.batch and sample=q.sample returning * into q;
  if rev>0 then
    if cardinality(q.requested)=0 then
      update private.quality_items set state='resubmitted',decision=null where batch=q.batch and sample=q.sample;
    end if;
    return;
  end if;
  select count(distinct private.qc_signature(a.body))>1 into mismatch from private.quality_answers a
    where a.batch=q.batch and a.sample=q.sample and a.revision=1 having count(*)=cardinality(q.reviewers);
  if not found then return; end if;
  if mismatch or q.audit or q.flagged then
    update private.quality_items set state='review',disputed=mismatch,ready_at=now() where batch=q.batch and sample=q.sample;
  else
    perform private.qc_apply(q,body,false);
  end if;
end $$;

create function public.quality_batches(p_project uuid) returns jsonb language sql stable security definer set search_path=pg_catalog as $$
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
    'pending',(select count(*) from private.quality_items where batch=b.id and state in ('review','resubmitted')
      and not auth.uid()=any(reviewers))) order by b.created_at desc),'[]')
  from private.quality_batches b join public.datasets d on d.id=b.dataset_id
  where d.project_id=p_project and private.has_role(p_project,'reviewer') and
    (private.has_role(p_project,'admin') or auth.uid()=any(private.qc_managers(p_project,b.config)))
$$;

-- Only an admin can move unfinished work, and only within the original eligible pool.
create function public.reassign_quality(p_batch uuid,p_sample uuid,p_version integer,p_from uuid,p_to uuid default null)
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
      or not exists(select from unnest(private.qc_managers(project,b.config)) u where not u=any(replacement))
      then raise exception 'Choose another eligible participant with an independent manager.'; end if;
    update private.assignment_items i set assignment_id=target, quality_draft=null from private.assignments a
      where i.assignment_id=a.id and a.bulk_id=p_batch and a.assignee=p_from and i.sample_id=p_sample and i.checked_at is null;
    if not found then raise exception 'Already submitted.'; end if;
    update private.quality_items set reviewers=replacement,version=version+1 where batch=p_batch and sample=p_sample;
  end if;
  insert into private.quality_actions(batch,sample,version,action,details)
    values(p_batch,p_sample,p_version,'reassign',jsonb_build_object('from',p_from,'to',p_to));
end $$;
revoke all on function public.reassign_quality(uuid,uuid,integer,uuid,uuid) from public,anon,authenticated;
grant execute on function public.reassign_quality(uuid,uuid,integer,uuid,uuid) to authenticated;

create function public.quality_report(p_batch uuid,p_after integer default -1,p_scope text default 'all')
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare b private.quality_batches; project uuid;
begin
  select * into b from private.quality_batches where id=p_batch;
  select project_id into project from public.datasets where id=b.dataset_id;
  if not private.has_role(project,'reviewer') or not (private.has_role(project,'admin')
    or auth.uid()=any(private.qc_managers(project,b.config))) then raise exception 'not_allowed'; end if;
  return (select coalesce(jsonb_agg(t order by t.sample_index),'[]') from (
    select q.*,s.sample_index,s.language,
      (select jsonb_agg(a order by a.revision,a.reviewer) from private.quality_answers a
        where a.batch=q.batch and a.sample=q.sample) answers,
      (select coalesce(jsonb_agg(h order by h.version),'[]') from private.quality_actions h
        where h.batch=q.batch and h.sample=q.sample) history
    from private.quality_items q join public.samples s on s.id=q.sample
    where q.batch=b.id and q.state<>'collecting' and s.sample_index>p_after
      and case p_scope when 'agreement' then q.mode<>'Single'
        when 'queue' then q.state<>'applied' or q.manager is not null
        when 'all' then true else false end
    order by s.sample_index limit 200) t);
end $$;

create function public.decide_quality(p_batch uuid,p_sample uuid,p_version integer,p_action text,
  p_body jsonb default null,p_note text default '',p_reviewers uuid[] default '{}')
returns void language plpgsql security definer set search_path=pg_catalog as $$
declare
  q private.quality_items;
  b private.quality_batches;
  project uuid;
  body jsonb;
begin
  select * into b from private.quality_batches where id=p_batch;
  select project_id into project from public.datasets where id=b.dataset_id;
  if not private.has_role(project,'reviewer') or not auth.uid()=any(private.qc_managers(project,b.config))
    then raise exception 'not_allowed'; end if;
  select * into q from private.quality_items where batch=p_batch and sample=p_sample for update;
  if not found or q.state not in ('review','resubmitted') or auth.uid()=any(q.reviewers) then raise exception 'not_allowed'; end if;
  if q.version is distinct from p_version then raise exception 'stale_version'; end if;
  if p_action='request' then
    if exists(select from unnest(p_reviewers) r where not exists(select from public.project_members m
        where m.project_id=project and m.user_id=r and m.role<='reviewer')) then raise exception 'Reviewer unavailable.'; end if;
    if nullif(btrim(p_note),'') is null or coalesce(cardinality(p_reviewers),0)=0 or not p_reviewers <@ q.reviewers
      then raise exception 'Choose reviewers and provide feedback.'; end if;
    update private.quality_items set state='revision',requested=p_reviewers,feedback=p_note,version=version+1,decision=null
      where batch=p_batch and sample=p_sample;
  elsif p_action in ('save','approve') then
    if jsonb_typeof(p_body->'annotations') is distinct from 'array' then raise exception 'invalid_sample'; end if;
    body:=private.qc_body(project,p_body,q.original);
    if p_action='approve' then
      perform private.qc_apply(q,body,true);
    else
      update private.quality_items set decision=body,version=version+1 where batch=p_batch and sample=p_sample;
    end if;
  else raise exception 'Invalid decision.'; end if;
  insert into private.quality_actions(batch,sample,version,action,details)
    values(p_batch,p_sample,q.version,p_action,jsonb_build_object('body',body,'note',p_note,'reviewers',p_reviewers));
end $$;

revoke all on function private.qc_managers(uuid,jsonb),private.qc_guard(),private.qc_role_change(),
 private.qc_body(uuid,jsonb,jsonb),private.qc_signature(jsonb),private.qc_apply(private.quality_items,jsonb,boolean)
 from public,anon,authenticated;
revoke all on function public.quality_access(uuid,uuid,boolean), public.create_quality_batch(uuid,text,jsonb,jsonb),
 public.quality_tasks(uuid,integer), public.submit_quality_task(uuid,uuid,integer,jsonb,text,boolean),
 public.quality_batches(uuid),public.quality_report(uuid,integer,text),public.decide_quality(uuid,uuid,integer,text,jsonb,text,uuid[]) from public,anon,authenticated;
grant execute on function public.quality_access(uuid,uuid,boolean), public.create_quality_batch(uuid,text,jsonb,jsonb),
 public.quality_tasks(uuid,integer), public.submit_quality_task(uuid,uuid,integer,jsonb,text,boolean),
 public.quality_batches(uuid),public.quality_report(uuid,integer,text),public.decide_quality(uuid,uuid,integer,text,jsonb,text,uuid[]) to authenticated;

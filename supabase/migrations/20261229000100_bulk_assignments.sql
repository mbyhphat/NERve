alter table private.assignments add column bulk_id uuid;

-- One JSON result keeps the preview independent of the API row limit.
create function public.bulk_assignment_samples(p_dataset uuid, p_sample_ids uuid[] default null)
returns jsonb language plpgsql stable security definer set search_path = pg_catalog as $$
declare
  project uuid;
begin
  if not private.dataset_access(p_dataset,'admin') then raise exception 'not_allowed'; end if;
  select project_id into project from public.datasets where id=p_dataset;
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
      'id',s.id,'version',s.version,'sample_index',s.sample_index,
      'tag_count',jsonb_array_length(s.annotations),'completed',s.review_status='completed',
      'assigned_to',array(
        select a.assignee from private.assignment_items i
        join private.assignments a on a.id=i.assignment_id
        join public.project_members m on m.project_id=project and m.user_id=a.assignee and m.role <= 'reviewer'
        where i.sample_id=s.id and i.checked_at is null
      )
    ) order by s.sample_index),'[]')
    from public.samples s where s.dataset_id=p_dataset and s.deleted_at is null
      and (p_sample_ids is null or s.id=any(p_sample_ids))
  );
end $$;

-- Commit the exact preview. Dataset locking serializes with single assignments.
create function public.create_bulk_assignment(
  p_dataset uuid, p_name text, p_allocations jsonb,
  p_exclude_completed boolean default true, p_exclude_assigned boolean default true
) returns uuid language plpgsql security definer set search_path = pg_catalog as $$
declare
  batch uuid := gen_random_uuid();
  aid uuid;
  part record;
  matched integer;
begin
  if not private.dataset_access(p_dataset,'admin') then raise exception 'not_allowed'; end if;
  if jsonb_typeof(p_allocations) is distinct from 'array' or p_exclude_completed is null or p_exclude_assigned is null
    then raise exception 'Invalid assignment preview.'; end if;
  if (select count(distinct assignee)<2 or count(assignee)<>count(*) or count(distinct id)<>count(*)
      from jsonb_to_recordset(p_allocations) as p(id uuid,assignee uuid))
    then raise exception 'Choose at least two members and assign every sample exactly once.'; end if;

  perform 1 from public.datasets where id=p_dataset for update;
  perform 1 from public.samples s
    join jsonb_to_recordset(p_allocations) as p(id uuid,version integer) on s.id=p.id and s.version=p.version
    where s.dataset_id=p_dataset and s.deleted_at is null
    order by s.id for share of s;
  get diagnostics matched = row_count;
  if matched <> jsonb_array_length(p_allocations) then
    raise exception 'Samples changed. Refresh the preview and try again.';
  end if;

  for part in
    select assignee,array_agg(id) as ids from jsonb_to_recordset(p_allocations) as p(id uuid,assignee uuid)
    group by assignee order by assignee
  loop
    aid := public.create_assignment(p_dataset,p_name,part.assignee,
      p_status => case when p_exclude_completed then 'pending'::public.review_status end,
      p_include_assigned => not p_exclude_assigned, p_sample_ids => part.ids);
    update private.assignments set bulk_id=batch where id=aid;
  end loop;
  return batch;
end $$;

drop function public.list_assignments(uuid);
create function public.list_assignments(p_project uuid)
returns table (id uuid, dataset_id uuid, dataset text, name text, assignee uuid,
  created_at timestamptz, total bigint, checked bigint, bulk_id uuid)
language sql stable security definer set search_path = pg_catalog as $$
  select a.id, d.id, d.name, a.name, a.assignee, a.created_at,
    count(s.id), count(i.checked_at) filter (where s.id is not null), a.bulk_id
  from private.assignments a join public.datasets d on a.dataset_id = d.id
  left join private.assignment_items i on i.assignment_id = a.id
  left join public.samples s on s.id = i.sample_id and s.deleted_at is null
  where d.project_id = p_project and d.ready_at is not null
    and (private.has_role(p_project,'admin') or
      (a.assignee = auth.uid() and private.has_role(p_project,'reviewer')))
  group by a.id, d.id order by a.created_at desc, a.id;
$$;

revoke all on function public.bulk_assignment_samples(uuid,uuid[]),
  public.create_bulk_assignment(uuid,text,jsonb,boolean,boolean), public.list_assignments(uuid)
  from public, anon, authenticated;
grant execute on function public.bulk_assignment_samples(uuid,uuid[]),
  public.create_bulk_assignment(uuid,text,jsonb,boolean,boolean), public.list_assignments(uuid)
  to authenticated;

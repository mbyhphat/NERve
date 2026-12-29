-- Keep reserved QC samples out of legacy security-definer reads, editing and assignment queues.

create or replace function public.list_samples(
  p_dataset_id uuid, p_status public.review_status default null, p_label text default null,
  p_search text default null, p_reviewer uuid default null, p_after integer default -1, p_limit integer default 100
)
returns table (
  id uuid, sample_index integer, preview text, language text, tag_count integer,
  review_status public.review_status, version integer, updated_by uuid, completed_by uuid,
  approved_at timestamptz, locked_by uuid, locked_until timestamptz
)
language sql stable security definer set search_path = pg_catalog
as $$
  select s.id, s.sample_index, left(s.text, 160), s.language, jsonb_array_length(s.annotations),
         s.review_status, s.version, s.updated_by, s.completed_by, s.approved_at, s.locked_by, s.locked_until
  from public.samples s
  where s.dataset_id = p_dataset_id and s.deleted_at is null and not private.qc_reserved(s.id) and s.sample_index > p_after
    and private.dataset_access(p_dataset_id, 'viewer')
    and (p_status is null or s.review_status = p_status)
    and (p_label is null or s.annotations @> jsonb_build_array(jsonb_build_object('label', p_label)))
    and (p_search is null or strpos(lower(s.text), lower(p_search)) > 0)
    and (p_reviewer is null or coalesce(s.completed_by,s.updated_by) = p_reviewer)
  order by s.sample_index limit greatest(1, least(p_limit, 501));
$$;

create or replace function public.list_value_samples(
  p_dataset_id uuid, p_label text, p_value text, p_cursor integer default -1,
  p_backward boolean default false, p_limit integer default 51
)
returns table (
  id uuid, sample_index integer, preview text, language text, tag_count integer,
  review_status public.review_status, version integer, updated_by uuid, completed_by uuid,
  approved_at timestamptz, locked_by uuid, locked_until timestamptz
)
language sql stable security definer set search_path = pg_catalog
as $$
  -- Keep each direction indexable even when PostgreSQL reuses a generic plan.
  with matches as not materialized (
    select s.id, s.sample_index, left(s.text, 160), s.language, jsonb_array_length(s.annotations),
           s.review_status, s.version, s.updated_by, s.completed_by, s.approved_at, s.locked_by, s.locked_until
    from public.samples s
    where s.dataset_id = p_dataset_id and s.deleted_at is null and not private.qc_reserved(s.id)
      and private.dataset_access(p_dataset_id, 'viewer')
      and s.annotations @> jsonb_build_array(jsonb_build_object('label', p_label, 'value', p_value))
  ), page as (
    (select * from matches where not p_backward and sample_index > p_cursor
      order by sample_index limit greatest(1, least(p_limit, 51)))
    union all
    (select * from matches where p_backward and sample_index < p_cursor
      order by sample_index desc limit greatest(1, least(p_limit, 51)))
  )
  select * from page order by case when p_backward then -sample_index else sample_index end;
$$;

create or replace function public.label_values(
  p_dataset_id uuid, p_label text, p_search text default null,
  p_offset integer default 0, p_limit integer default 50
)
returns table (value text, occurrences bigint, samples bigint, total_values bigint)
language sql stable security definer set search_path = pg_catalog
as $$
  select a ->> 'value', count(*), count(distinct s.id), count(*) over ()
  from public.samples s cross join lateral jsonb_array_elements(s.annotations) a
  where s.dataset_id = p_dataset_id and s.deleted_at is null and not private.qc_reserved(s.id)
    and private.dataset_access(p_dataset_id, 'viewer')
    and s.annotations @> jsonb_build_array(jsonb_build_object('label', p_label))
    and a ->> 'label' = p_label
    and (p_search is null or strpos(lower(a ->> 'value'), lower(p_search)) > 0)
  group by 1
  order by 2 desc, 1
  limit greatest(1, least(p_limit, 100)) offset greatest(0, p_offset);
$$;

create or replace function public.search_id_samples(
  p_dataset_id uuid, p_ids uuid[], p_indices integer[],
  p_status public.review_status default null, p_label text default null, p_value text default null,
  p_search text default null, p_reviewer uuid default null,
  p_assignment uuid default null, p_checked boolean default null
) returns table (
  id uuid, sample_index integer, preview text, language text, tag_count integer,
  review_status public.review_status, version integer, updated_by uuid, completed_by uuid,
  approved_at timestamptz, locked_by uuid, locked_until timestamptz
) language sql stable security definer set search_path = pg_catalog as $$
  select s.id, s.sample_index, left(s.text, 160), s.language, jsonb_array_length(s.annotations),
    s.review_status, s.version, s.updated_by, s.completed_by, s.approved_at, s.locked_by, s.locked_until
  from public.samples s
  where s.dataset_id = p_dataset_id and s.deleted_at is null and not private.qc_reserved(s.id)
    and private.dataset_access(p_dataset_id, 'viewer')
    and (s.id = any(p_ids) or s.sample_index = any(p_indices))
    and (p_status is null or s.review_status = p_status)
    and (p_search is null or strpos(lower(s.text), lower(p_search)) > 0)
    and (p_reviewer is null or coalesce(s.completed_by,s.updated_by) = p_reviewer)
    and (p_label is null or s.annotations @> jsonb_build_array(
      jsonb_strip_nulls(jsonb_build_object('label', p_label, 'value', p_value))))
    and (p_assignment is null or exists (
      select from private.assignments a join private.assignment_items i on i.assignment_id = a.id
      where a.id = p_assignment and a.dataset_id = p_dataset_id and i.sample_id = s.id
        and (i.checked_at is not null) = p_checked
        and (private.dataset_access(p_dataset_id, 'admin') or
          (a.assignee = auth.uid() and private.dataset_access(p_dataset_id, 'reviewer')))
    ))
  order by s.sample_index;
$$;

create or replace function public.list_assignment_samples(
  p_assignment uuid, p_checked boolean, p_cursor integer, p_backward boolean, p_limit integer
) returns table (
  id uuid, sample_index integer, preview text, language text, tag_count integer,
  review_status public.review_status, version integer, updated_by uuid, completed_by uuid,
  approved_at timestamptz, locked_by uuid, locked_until timestamptz
) language sql stable security definer set search_path = pg_catalog as $$
  with items as not materialized (
    select i.sample_index, s.id, s.text, s.language, s.annotations, s.review_status, s.version,
      s.updated_by, s.completed_by, s.approved_at, s.locked_by, s.locked_until
    from private.assignments a join private.assignment_items i on i.assignment_id = a.id
    join public.samples s on s.id = i.sample_id and s.dataset_id = a.dataset_id
    where a.id = p_assignment and s.deleted_at is null and not private.qc_reserved(s.id) and (i.checked_at is not null) = p_checked
      and (private.dataset_access(a.dataset_id,'admin') or
        (a.assignee = auth.uid() and private.dataset_access(a.dataset_id,'reviewer')))
  ), page as (
    (select * from items where not p_backward and sample_index > p_cursor
      order by sample_index limit greatest(1, least(p_limit,51)))
    union all
    (select * from items where p_backward and sample_index < p_cursor
      order by sample_index desc limit greatest(1, least(p_limit,51)))
  )
  select p.id, p.sample_index, left(p.text,160), p.language, jsonb_array_length(p.annotations),
    p.review_status, p.version, p.updated_by, p.completed_by, p.approved_at, p.locked_by, p.locked_until
  from page p order by case when p_backward then -p.sample_index else p.sample_index end;
$$;

create or replace function public.create_assignment(
  p_dataset uuid, p_name text, p_assignee uuid, p_status public.review_status default null,
  p_first integer default 1, p_last integer default null, p_count integer default null,
  p_label text default null, p_value text default null, p_reviewer uuid default null,
  p_include_assigned boolean default false, p_sample_ids uuid[] default null
) returns uuid language plpgsql security definer set search_path = pg_catalog as $$
declare
  project uuid;
  result uuid;
  assigned integer;
begin
  if not private.dataset_access(p_dataset, 'admin') then raise exception 'not_allowed'; end if;
  select project_id into project from public.datasets where id = p_dataset for update;
  if not exists (select from public.project_members
      where project_id = project and user_id = p_assignee and role <= 'reviewer')
    then raise exception 'Choose a project member with review access.'; end if;
  if p_name is null or length(btrim(p_name)) not between 1 and 160
    or p_first is null or p_first < 1 or p_last < p_first or p_count < 1
    or (p_value is not null and p_label is null)
    then raise exception 'Check the assignment name, sample range and filters.'; end if;

  insert into private.assignments(dataset_id, name, assignee, created_by)
    values (p_dataset, btrim(p_name), p_assignee, auth.uid()) returning id into result;
  insert into private.assignment_items(assignment_id, sample_id, sample_index)
    select result, s.id, s.sample_index
    from public.samples s
    where s.dataset_id = p_dataset and s.deleted_at is null and not private.qc_reserved(s.id)
      and (p_sample_ids is null or s.id = any(p_sample_ids))
      and s.sample_index >= p_first - 1 and (p_last is null or s.sample_index < p_last)
      and (p_status is null or s.review_status = p_status)
      and (p_reviewer is null or s.completed_by = p_reviewer)
      and (p_label is null or s.annotations @> jsonb_build_array(
        jsonb_strip_nulls(jsonb_build_object('label', p_label, 'value', p_value))))
      and not exists (
        select from private.assignment_items i join private.assignments a on a.id = i.assignment_id
        join public.project_members m on m.project_id = project and m.user_id = a.assignee and m.role <= 'reviewer'
        where i.sample_id = s.id and i.checked_at is null
          and (not p_include_assigned or a.assignee = p_assignee)
      )
    order by s.sample_index limit p_count;
  get diagnostics assigned = row_count;
  if p_sample_ids is not null and assigned <> cardinality(p_sample_ids) then
    raise exception 'Some samples are unavailable or already assigned. No assignment was created.';
  end if;
  if not found then raise exception 'No available samples match these filters.'; end if;
  return result;
end;
$$;

create or replace function public.open_sample(p_dataset_id uuid, p_sample_id uuid default null)
returns jsonb language plpgsql security definer set search_path = pg_catalog
as $$
declare
  target public.samples;
begin
  if not private.dataset_access(p_dataset_id,'reviewer') then raise exception 'not_allowed'; end if;
  select * into target from public.samples
    where dataset_id = p_dataset_id and deleted_at is null and approved_at is null and not private.qc_reserved(id)
      and (locked_until is null or locked_until <= clock_timestamp())
      and case when p_sample_id is null then review_status = 'pending' else id = p_sample_id end
    order by sample_index limit 1 for update skip locked;
  if not found then
    if p_sample_id is null then return null; end if;
    raise exception 'sample_unavailable';
  end if;
  update public.samples set locked_by = auth.uid(), locked_until = clock_timestamp() + interval '120 seconds',
    lock_token = gen_random_uuid() where id = target.id returning * into target;
  return to_jsonb(target) - array['original_text','original_annotations','deleted_at'];
end;
$$;

create or replace function public.bulk_assignment_samples(p_dataset uuid, p_sample_ids uuid[] default null)
returns jsonb language plpgsql stable security definer set search_path = pg_catalog as $$
declare
  project uuid;
begin
  if not private.dataset_access(p_dataset,'admin') then raise exception 'not_allowed'; end if;
  select project_id into project from public.datasets where id=p_dataset;
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
      'id',s.id,'version',s.version,'sample_index',s.sample_index,
      'language',s.language,'labels',array(select distinct x->>'label' from jsonb_array_elements(s.annotations) x order by 1),
      'tag_count',jsonb_array_length(s.annotations),'completed',s.review_status='completed',
      'assigned_to',array(
        select a.assignee from private.assignment_items i
        join private.assignments a on a.id=i.assignment_id
        join public.project_members m on m.project_id=project and m.user_id=a.assignee and m.role <= 'reviewer'
        where i.sample_id=s.id and i.checked_at is null
      )
    ) order by s.sample_index),'[]')
    from public.samples s where s.dataset_id=p_dataset and s.deleted_at is null and not private.qc_reserved(s.id)
      and (p_sample_ids is null or s.id=any(p_sample_ids))
  );
end $$;

drop function public.list_assignments(uuid);
create function public.list_assignments(p_project uuid)
returns table (id uuid, dataset_id uuid, dataset text, name text, assignee uuid,
  created_at timestamptz, total bigint, checked bigint, bulk_id uuid, quality boolean)
language sql stable security definer set search_path = pg_catalog as $$
  select a.id, d.id, d.name, a.name, a.assignee, a.created_at,
    count(s.id), count(i.checked_at) filter (where s.id is not null), a.bulk_id, exists(select from private.quality_batches b where b.id=a.bulk_id)
  from private.assignments a join public.datasets d on a.dataset_id = d.id
  left join private.assignment_items i on i.assignment_id = a.id
  left join public.samples s on s.id = i.sample_id and s.deleted_at is null
  where d.project_id = p_project and d.ready_at is not null
    and (private.has_role(p_project,'admin') or
      (a.assignee = auth.uid() and private.has_role(p_project,'reviewer')))
  group by a.id, d.id order by a.created_at desc, a.id;
$$;
revoke all on function public.list_assignments(uuid) from public,anon,authenticated;
grant execute on function public.list_assignments(uuid) to authenticated;

create or replace function public.create_export_batch(p_dataset_id uuid, p_selection public.export_selection)
returns public.export_batches language plpgsql security definer set search_path = pg_catalog
as $$
declare
  batch public.export_batches;
  n integer;
begin
  if not private.dataset_access(p_dataset_id, 'admin') then raise exception 'not_allowed'; end if;
  perform 1 from public.datasets where id = p_dataset_id for update;
  insert into public.export_batches(dataset_id, selection, created_by)
    values (p_dataset_id, p_selection, auth.uid()) returning * into batch;

  with chosen as materialized (
    select s.id, s.sample_index, s.version, s.text, s.language, s.annotations
    from public.samples s
    where s.dataset_id = p_dataset_id and s.deleted_at is null and
      case p_selection
        when 'qc_ready' then s.review_status='completed' and not private.qc_reserved(s.id)
          and (s.approved_at is not null or not exists(select from private.quality_items q where q.sample=s.id)
            or exists(select from private.quality_items q where q.sample=s.id and q.applied_version=s.version))
        when 'all' then true
        when 'completed' then s.review_status = 'completed'
        when 'approved' then s.approved_at is not null
        when 'remaining' then s.approved_at is null
        when 'new_approved' then s.approved_at is not null and not exists (
          select from public.export_batch_items i join public.export_batches b on b.id = i.batch_id
          where i.sample_id = s.id and i.version = s.version and b.selection in ('approved','new_approved')
        )
      end
  ), snapshots as (
    insert into private.export_snapshots(sample_id, version, payload)
      select c.id, c.version, private.training_row(c.text, c.language, c.annotations)
      from chosen c where not exists (
        select from private.export_snapshots e where e.sample_id = c.id and e.version = c.version
      )
  )
  insert into public.export_batch_items(batch_id, sample_index, sample_id, version)
    select batch.id, sample_index, id, version from chosen;
  get diagnostics n = row_count;
  if n = 0 then
    delete from public.export_batches where id = batch.id;
    return null;
  end if;
  update public.export_batches set sample_count = n where id = batch.id returning * into batch;
  return batch;
end;
$$;

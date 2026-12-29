-- Plan optional filters with their actual values so an unfiltered cursor can stop at LIMIT.
-- Use anti-joins inside privileged reads. Direct table reads still use the restrictive QC policies.
create or replace function public.list_samples(
  p_dataset_id uuid, p_status public.review_status default null, p_label text default null,
  p_search text default null, p_reviewer uuid default null, p_after integer default -1, p_limit integer default 100
)
returns table (
  id uuid, sample_index integer, preview text, language text, tag_count integer,
  review_status public.review_status, version integer, updated_by uuid, completed_by uuid,
  approved_at timestamptz, locked_by uuid, locked_until timestamptz
)
language plpgsql stable security definer set search_path = pg_catalog set plan_cache_mode = force_custom_plan
as $$
begin
  return query
  select s.id, s.sample_index, left(s.text, 160), s.language, jsonb_array_length(s.annotations),
         s.review_status, s.version, s.updated_by, s.completed_by, s.approved_at, s.locked_by, s.locked_until
  from public.samples s
  where s.dataset_id = p_dataset_id and s.deleted_at is null and s.sample_index > p_after
    and not exists (select from private.quality_items q where q.sample = s.id and q.state <> 'applied')
    and private.dataset_access(p_dataset_id, 'viewer')
    and (p_status is null or s.review_status = p_status)
    and (p_label is null or s.annotations @> jsonb_build_array(jsonb_build_object('label', p_label)))
    and (p_search is null or lower(s.text) like
      '%' || replace(replace(replace(lower(p_search), '!', '!!'), '%', '!%'), '_', '!_') || '%' escape '!')
    and (p_reviewer is null or coalesce(s.completed_by,s.updated_by) = p_reviewer)
  order by s.sample_index limit greatest(1, least(p_limit, 501));
end;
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
    where s.dataset_id = p_dataset_id and s.deleted_at is null
      and not exists (select from private.quality_items q where q.sample = s.id and q.state <> 'applied')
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
  where s.dataset_id = p_dataset_id and s.deleted_at is null
    and not exists (select from private.quality_items q where q.sample = s.id and q.state <> 'applied')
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
  where s.dataset_id = p_dataset_id and s.deleted_at is null
    and not exists (select from private.quality_items q where q.sample = s.id and q.state <> 'applied')
    and private.dataset_access(p_dataset_id, 'viewer')
    and (s.id = any(p_ids) or s.sample_index = any(p_indices))
    and (p_status is null or s.review_status = p_status)
    and (p_search is null or lower(s.text) like
      '%' || replace(replace(replace(lower(p_search), '!', '!!'), '%', '!%'), '_', '!_') || '%' escape '!')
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
    where a.id = p_assignment and s.deleted_at is null
      and not exists (select from private.quality_items q where q.sample = s.id and q.state <> 'applied')
      and (i.checked_at is not null) = p_checked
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

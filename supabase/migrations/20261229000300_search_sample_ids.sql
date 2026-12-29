-- Resolve numbers and UUIDs in the same scope as the list, including on subsequent navigation.
create function public.search_id_samples(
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
revoke all on function public.search_id_samples(uuid,uuid[],integer[],public.review_status,text,text,text,uuid,uuid,boolean)
  from public, anon, authenticated;
grant execute on function public.search_id_samples(uuid,uuid[],integer[],public.review_status,text,text,text,uuid,uuid,boolean)
  to authenticated;

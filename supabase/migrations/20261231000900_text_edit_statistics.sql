create function public.text_edit_statistics(p_dataset_id uuid, p_from date default null, p_to date default null)
returns table (reviewer uuid, checked bigint, text_edited bigint, total_edits bigint)
language plpgsql stable security definer set search_path = pg_catalog as $$
declare
  since timestamptz := coalesce(p_from::timestamp at time zone 'Asia/Ho_Chi_Minh', '-infinity');
  until_day timestamptz := coalesce((p_to + 1)::timestamp at time zone 'Asia/Ho_Chi_Minh', 'infinity');
begin
  if not private.dataset_access(p_dataset_id, 'admin') then raise exception 'not_allowed'; end if;
  if p_from > p_to then raise exception 'Invalid date range.'; end if;

  -- An unchanged assignment check can have no audit event. A save can also
  -- happen outside an assignment. Count the union once per reviewer and sample.
  return query
  with activity as (
    select a.assignee as actor, i.sample_id, false as edited
    from private.assignments a join private.assignment_items i on i.assignment_id = a.id
    where a.dataset_id = p_dataset_id and i.checked_at >= since and i.checked_at < until_day
    union all
    select e.actor_id, e.sample_id, e.changes ? 'start'
    from public.audit_events e
    where e.dataset_id = p_dataset_id and e.created_at >= since and e.created_at < until_day
      and (e.action = 'completed' or e.changes ? 'start')
  )
  select x.actor, count(distinct x.sample_id), count(distinct x.sample_id) filter (where x.edited),
    count(*) filter (where x.edited)
  from activity x join private.samples s on s.id = x.sample_id and s.dataset_id = p_dataset_id
  where s.deleted_at is null and not exists (
    select from private.quality_items q where q.sample = s.id and q.state <> 'applied'
  )
  group by x.actor order by 3 desc, 4 desc, x.actor;
end $$;

-- Invoker rights keep the same sample and history visibility as Review.
create function public.text_edit_history(p_dataset_id uuid, p_reviewer uuid,
  p_from date default null, p_to date default null, p_before bigint default null)
returns table (event_id bigint, sample_index integer, created_at timestamptz, removed_text text, added_text text)
language plpgsql stable security invoker set search_path = pg_catalog as $$
begin
  if not private.dataset_access(p_dataset_id, 'admin') then raise exception 'not_allowed'; end if;
  if p_from > p_to then raise exception 'Invalid date range.'; end if;

  return query
  select e.id, s.sample_index, e.created_at, e.changes->>'removed_text', e.changes->>'added_text'
  from public.audit_events e join public.samples s on s.id = e.sample_id and s.dataset_id = e.dataset_id
  where e.dataset_id = p_dataset_id and e.actor_id = p_reviewer and e.changes ? 'start'
    and (p_from is null or e.created_at >= p_from::timestamp at time zone 'Asia/Ho_Chi_Minh')
    and (p_to is null or e.created_at < (p_to + 1)::timestamp at time zone 'Asia/Ho_Chi_Minh')
    and (p_before is null or e.id < p_before)
  order by e.id desc limit 21;
end $$;

revoke all on function public.text_edit_statistics(uuid,date,date),
  public.text_edit_history(uuid,uuid,date,date,bigint) from public, anon, authenticated;
grant execute on function public.text_edit_statistics(uuid,date,date),
  public.text_edit_history(uuid,uuid,date,date,bigint) to authenticated;

-- Count checks per assignment item. Revisions keep the original checked_at.
create function public.assignment_daily_activity(
  p_dataset_id uuid, p_from date, p_to date, p_timezone text, p_assignment uuid default null
) returns table (reviewer uuid, assigned bigint, prior_checks bigint, days jsonb)
language plpgsql stable security definer set search_path = pg_catalog as $$
declare
  range_start timestamptz;
  range_end timestamptz;
begin
  if not private.dataset_access(p_dataset_id, 'admin') then raise exception 'not_allowed'; end if;
  if p_from is null or p_to is null or p_to < p_from or p_timezone is null then
    raise exception 'Choose a valid date range and time zone.';
  end if;
  range_start := p_from::timestamp at time zone p_timezone;
  range_end := (p_to + 1)::timestamp at time zone p_timezone;

  return query
  with items as (
    select a.assignee, i.sample_id, i.checked_at
    from private.assignments a
    left join (private.assignment_items i join public.samples s on s.id = i.sample_id and s.deleted_at is null)
      on i.assignment_id = a.id
    where a.dataset_id = p_dataset_id
      and (p_assignment is null or a.id = p_assignment or a.bulk_id = p_assignment)
  ), totals as (
    select assignee, count(sample_id) as n, count(*) filter (where checked_at < range_start) as prior
    from items group by assignee
  ), checks as (
    select assignee, (checked_at at time zone p_timezone)::date as day, count(*) as checked,
      min(checked_at) as first_check, max(checked_at) as last_check
    from items where checked_at >= range_start and checked_at < range_end
    group by 1, 2
  ), checked_samples as (
    -- Audit events have no assignment ID. Match each actor/sample once across assignments.
    select assignee, sample_id, min(checked_at) as first_checked
    from items where checked_at < range_end group by assignee, sample_id
  ), edits as (
    select c.assignee, (e.created_at at time zone p_timezone)::date as day,
      count(distinct e.sample_id) as changed,
      count(distinct e.sample_id) filter (where e.created_at > c.first_checked) as revised,
      count(distinct e.sample_id) filter (where e.changes ? 'start') as text_edits,
      sum(tags.added) as added, sum(tags.removed) as removed, sum(tags.edited) as edited
    from checked_samples c
    join public.audit_events e on e.actor_id = c.assignee and e.sample_id = c.sample_id
      and e.dataset_id = p_dataset_id and e.action = 'completed'
      and e.created_at >= c.first_checked and e.created_at >= range_start and e.created_at < range_end
    cross join lateral (
      -- Match History: pair tags by ID and ignore offset shifts caused by a text edit.
      select count(*) filter (where old_tag is null) as added,
        count(*) filter (where new_tag is null) as removed,
        count(*) filter (where old_tag is not null and new_tag is not null and (
          old_tag->>'label' <> new_tag->>'label' or old_tag->>'value' <> new_tag->>'value'
          or (old_tag->>'start' <> new_tag->>'start' and not (
            e.changes ? 'start'
            and (old_tag->>'start')::int >= (e.changes->>'start')::int + private.utf16_length(e.changes->>'removed_text')
            and (new_tag->>'start')::int - (old_tag->>'start')::int =
              private.utf16_length(e.changes->>'added_text') - private.utf16_length(e.changes->>'removed_text')
          ))
        )) as edited
      from jsonb_array_elements(e.changes->'removed') old_tag
      full join jsonb_array_elements(e.changes->'added') new_tag on old_tag->>'id' = new_tag->>'id'
    ) tags
    where e.changes ?| array['start','removed','added']
    group by 1, 2
  ), daily as (
    select assignee, day, checked, first_check, last_check, changed, revised, text_edits, added, removed, edited
    from checks full join edits using (assignee, day)
  )
  select t.assignee, t.n, t.prior,
    coalesce(jsonb_object_agg(d.day, jsonb_strip_nulls(to_jsonb(d) - 'day' - 'assignee'))
      filter (where d.day is not null), '{}')
  from totals t left join daily d using (assignee)
  group by t.assignee, t.n, t.prior;
end;
$$;

revoke all on function public.assignment_daily_activity(uuid, date, date, text, uuid) from public, anon, authenticated;
grant execute on function public.assignment_daily_activity(uuid, date, date, text, uuid) to authenticated;

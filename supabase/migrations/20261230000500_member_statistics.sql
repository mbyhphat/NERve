create or replace function public.daily_completions(p_dataset_id uuid, p_timezone text)
returns table (day date, completed bigint)
language sql stable security definer set search_path = pg_catalog
as $$
  with dates as (
    select (now() at time zone p_timezone)::date - n as day from generate_series(0,13) n
    where private.dataset_access(p_dataset_id, 'viewer')
  ), counts as (
    select (completed_at at time zone p_timezone)::date as day, count(*) as total
    from public.samples
    where dataset_id = p_dataset_id and review_status = 'completed' and deleted_at is null
      and completed_at >= ((now() at time zone p_timezone)::date - 13)::timestamp at time zone p_timezone
    group by 1
  )
  select d.day, coalesce(c.total, 0)
  from dates d left join counts c using (day) order by d.day;
$$;

-- Members see counts across all assignments, with fixed day boundaries and no audit details.
create function public.assignment_daily_summary(p_dataset_id uuid, p_from date, p_to date)
returns table (reviewer uuid, assigned bigint, prior_checks bigint, days jsonb)
language plpgsql stable security definer set search_path = pg_catalog as $$
begin
  if not private.dataset_access(p_dataset_id, 'viewer') then raise exception 'not_allowed'; end if;
  if p_from is null or p_to is null or p_to < p_from or p_to - p_from > 365 then
    raise exception 'Choose a valid date range of up to 366 days.';
  end if;

  return query
  with daily as (
    select a.assignee, (i.checked_at at time zone 'Asia/Ho_Chi_Minh')::date as day,
      count(i.sample_id) as checks
    from private.assignments a
    left join (private.assignment_items i join public.samples s on s.id = i.sample_id and s.deleted_at is null)
      on i.assignment_id = a.id
    where a.dataset_id = p_dataset_id
    group by 1, 2
  )
  select assignee, sum(checks)::bigint,
    coalesce(sum(checks) filter (where day < p_from), 0)::bigint,
    coalesce(jsonb_object_agg(day, jsonb_build_object('checked', checks))
      filter (where day between p_from and p_to), '{}'::jsonb)
  from daily group by assignee;
end $$;
revoke all on function public.assignment_daily_summary(uuid, date, date) from public, anon, authenticated;
grant execute on function public.assignment_daily_summary(uuid, date, date) to authenticated;

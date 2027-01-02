alter table private.assignments
  add column cancelled_at timestamptz,
  add column released integer not null default 0;

drop function public.list_assignments(uuid);
create function public.list_assignments(p_project uuid)
returns table (id uuid, dataset_id uuid, dataset text, name text, assignee uuid,
  created_at timestamptz, total bigint, checked bigint, bulk_id uuid, quality boolean,
  unstarted boolean, cancelled_at timestamptz, released integer)
language sql stable security definer set search_path = pg_catalog as $$
  select a.id, d.id, d.name, a.name, a.assignee, a.created_at,
    count(s.id), count(i.checked_at) filter (where s.id is not null), a.bulk_id,
    exists(select from private.quality_batches b where b.id=a.bulk_id),
    a.cancelled_at is null and bool_and(i.checked_at is null and i.quality_draft is null),
    a.cancelled_at, a.released
  from private.assignments a join public.datasets d on a.dataset_id = d.id
  left join private.assignment_items i on i.assignment_id = a.id
  left join public.samples s on s.id = i.sample_id and s.deleted_at is null
  where d.project_id = p_project and d.ready_at is not null
    and (private.has_role(p_project,'admin') or
      (a.assignee = auth.uid() and private.has_role(p_project,'reviewer')))
  group by a.id, d.id order by a.created_at desc, a.id;
$$;

-- Deletion and cancellation must serialize with each other, creation and in-flight checks.
create function private.close_assignments(p_id uuid, p_group boolean, p_cancel boolean)
returns void language plpgsql set search_path = pg_catalog as $$
declare
  dataset uuid;
  targets uuid[];
  quality boolean;
begin
  select d.id into dataset from public.datasets d join private.assignments a on a.dataset_id=d.id
    where (case when p_group then a.bulk_id else a.id end)=p_id
      and private.dataset_access(d.id,'admin')
    limit 1 for no key update of d;
  if not found then raise exception 'not_allowed'; end if;

  select array_agg(a.id), bool_or(b.id is not null) into targets, quality
  from private.assignments a left join private.quality_batches b on b.id=a.bulk_id
  where a.dataset_id=dataset and (case when p_group then a.bulk_id else a.id end)=p_id;
  if targets is null then raise exception 'Assignment no longer available.'; end if;

  if quality then
    if p_group is not true then
      raise exception 'Quality assignments must be % as a group.', case when p_cancel then 'cancelled' else 'deleted' end;
    end if;
    perform 1 from private.quality_items where batch=p_id order by sample for update;
  end if;
  perform 1 from private.assignment_items where assignment_id=any(targets)
    order by assignment_id, sample_index for update;

  if not p_cancel then
    if exists(select from private.assignments where id=any(targets) and cancelled_at is not null)
      or exists(select from private.assignment_items where assignment_id=any(targets)
        and (checked_at is not null or quality_draft is not null)) then
      raise exception 'Cannot delete cancelled assignments or assignments with checked samples or saved drafts.';
    end if;
    delete from private.assignments where id=any(targets);
    if quality then
      delete from private.quality_batches where id=p_id and dataset_id=dataset;
    end if;
    return;
  end if;

  if not exists(select from private.assignment_items where assignment_id=any(targets) and checked_at is null)
    then raise exception 'No remaining checks to cancel.'; end if;
  if not exists(select from private.assignment_items where assignment_id=any(targets) and checked_at is not null)
    then raise exception 'Only assignments with checks can be cancelled.'; end if;

  if quality then
    -- Removing a shared task would cascade to every private answer for that sample.
    if exists(select from private.assignment_items where assignment_id=any(targets)
        and checked_at is null and quality_draft is not null) then
      raise exception 'Submit saved drafts before cancelling this group.';
    end if;
    if exists(select from private.quality_items q join private.quality_answers r
        on r.batch=q.batch and r.sample=q.sample where q.batch=p_id and q.state='collecting') then
      raise exception 'Finish partially submitted shared samples before cancelling this group.';
    end if;
    delete from private.quality_items where batch=p_id and state='collecting';
  else
    -- Release only the outgoing assignee's lease on an unchecked sample.
    update private.samples s set locked_by=null, locked_until=null, lock_token=null
    from private.assignment_items i join private.assignments a on a.id=i.assignment_id
    where i.assignment_id=any(targets) and i.checked_at is null
      and s.id=i.sample_id and s.locked_by=a.assignee;
  end if;

  -- Removing only pending links makes the samples available to existing allocation queries.
  with removed as (
    delete from private.assignment_items where assignment_id=any(targets) and checked_at is null
    returning assignment_id, sample_id
  )
  update private.assignments a set cancelled_at=now(), released=r.n
    from (select i.assignment_id, count(s.id) as n from removed i
      left join private.samples s on s.id=i.sample_id and s.deleted_at is null
      group by i.assignment_id) r
    where a.id=r.assignment_id;
end $$;

create or replace function public.delete_assignment(p_id uuid, p_group boolean default false)
returns void language sql security definer set search_path = pg_catalog as $$
  select private.close_assignments(p_id,p_group,false)
$$;
create function public.cancel_assignment(p_id uuid, p_group boolean default false)
returns void language sql security definer set search_path = pg_catalog as $$
  select private.close_assignments(p_id,p_group,true)
$$;

-- A stale editor cannot revise a retained check. Explicit QC feedback still needs a response.
create function private.guard_cancelled_check() returns trigger language plpgsql set search_path=pg_catalog as $$
begin
  if exists(select from private.assignments a where a.id=old.assignment_id and a.cancelled_at is not null
      and not exists(select from private.quality_items q where q.batch=a.bulk_id
        and q.sample=old.sample_id and a.assignee=any(q.requested))) then
    raise exception 'Assignment cancelled.';
  end if;
  return new;
end $$;
create trigger guard_cancelled_check before update of checked_version on private.assignment_items
  for each row when (old.checked_at is not null) execute function private.guard_cancelled_check();

revoke all on function private.close_assignments(uuid,boolean,boolean), private.guard_cancelled_check(),
  public.list_assignments(uuid), public.cancel_assignment(uuid,boolean) from public,anon,authenticated;
grant execute on function public.list_assignments(uuid), public.cancel_assignment(uuid,boolean) to authenticated;

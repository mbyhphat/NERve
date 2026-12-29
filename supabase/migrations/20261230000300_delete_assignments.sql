-- Progress excludes deleted samples, but any prior check or private draft protects the assignment.
drop function public.list_assignments(uuid);
create function public.list_assignments(p_project uuid)
returns table (id uuid, dataset_id uuid, dataset text, name text, assignee uuid,
  created_at timestamptz, total bigint, checked bigint, bulk_id uuid, quality boolean, unstarted boolean)
language sql stable security definer set search_path = pg_catalog as $$
  select a.id, d.id, d.name, a.name, a.assignee, a.created_at,
    count(s.id), count(i.checked_at) filter (where s.id is not null), a.bulk_id,
    exists(select from private.quality_batches b where b.id=a.bulk_id),
    bool_and(i.checked_at is null and i.quality_draft is null)
  from private.assignments a join public.datasets d on a.dataset_id = d.id
  left join private.assignment_items i on i.assignment_id = a.id
  left join public.samples s on s.id = i.sample_id and s.deleted_at is null
  where d.project_id = p_project and d.ready_at is not null
    and (private.has_role(p_project,'admin') or
      (a.assignee = auth.uid() and private.has_role(p_project,'reviewer')))
  group by a.id, d.id order by a.created_at desc, a.id;
$$;

create function public.delete_assignment(p_id uuid, p_group boolean default false)
returns void language plpgsql security definer set search_path = pg_catalog as $$
declare
  dataset uuid;
  targets uuid[];
  quality boolean;
begin
  -- Serialize assignment changes without blocking a review's audit foreign key.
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
    if p_group is not true then raise exception 'Quality assignments must be deleted as a group.'; end if;
    -- Quality submissions lock the shared task before writing the answer or draft.
    perform 1 from private.quality_items where batch=p_id order by sample for update;
  end if;

  -- Wait for any in-flight checks, then recheck all items while holding their row locks.
  perform 1 from private.assignment_items where assignment_id=any(targets)
    order by assignment_id, sample_index for update;
  if exists(select from private.assignment_items where assignment_id=any(targets)
      and (checked_at is not null or quality_draft is not null)) then
    raise exception 'Cannot delete assignments with checked samples or saved drafts.';
  end if;

  delete from private.assignments where id=any(targets);
  if quality then
    delete from private.quality_batches where id=p_id and dataset_id=dataset;
  end if;
end $$;

revoke all on function public.list_assignments(uuid), public.delete_assignment(uuid,boolean) from public,anon,authenticated;
grant execute on function public.list_assignments(uuid), public.delete_assignment(uuid,boolean) to authenticated;

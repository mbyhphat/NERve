-- Keep the first check timestamp and update only this assignment's version.
create function public.revise_assignment_sample(
  p_assignment uuid, p_sample_id uuid, p_version integer,
  p_token uuid, p_text text, p_annotations jsonb
) returns boolean language plpgsql security definer set search_path = pg_catalog as $$
declare
  saved_version integer;
begin
  perform 1 from private.assignments a
  join private.assignment_items i on i.assignment_id = a.id
  join public.samples s on s.id = i.sample_id and s.dataset_id = a.dataset_id
  where a.id = p_assignment and a.assignee = auth.uid() and private.dataset_access(a.dataset_id,'reviewer')
    and s.id = p_sample_id and s.deleted_at is null and i.checked_at is not null
  for update of s, i;
  if not found then raise exception 'Assignment item unavailable.'; end if;

  saved_version := (public.save_sample(p_sample_id, p_token, p_version, p_text, p_annotations) ->> 'version')::integer;
  update private.assignment_items set checked_version = saved_version
    where assignment_id = p_assignment and sample_id = p_sample_id;
  return true;
end;
$$;
revoke all on function public.revise_assignment_sample(uuid,uuid,integer,uuid,text,jsonb) from public, anon, authenticated;
grant execute on function public.revise_assignment_sample(uuid,uuid,integer,uuid,text,jsonb) to authenticated;

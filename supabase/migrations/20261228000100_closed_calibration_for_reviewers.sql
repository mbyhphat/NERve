-- All project reviewers can read results once a round is closed.
create or replace function public.calibration_rounds(p_project uuid)
returns jsonb language sql stable security definer set search_path = pg_catalog as $$
  select coalesce(jsonb_agg(to_jsonb(r) || jsonb_build_object('dataset',d.name,
    'labels', case when r.blind and r.phase='active' then '{}'::text[] else r.labels end, 'progress',
    (select jsonb_object_agg(reviewer, n) from (
      select reviewer, count(*) n from private.calibration_answers a
        where a.round_id=r.id group by reviewer
    ) counts)) order by r.created_at desc), '[]')
  from private.calibration_rounds r join public.datasets d on d.id=r.dataset_id
  where d.project_id=p_project and (private.has_role(p_project,'admin') or
    (private.has_role(p_project,'reviewer') and
      (r.phase='closed' or (r.phase <> 'draft' and auth.uid()=any(r.participants)))));
$$;

create or replace function public.calibration_items(p_round uuid)
returns jsonb language sql stable security definer set search_path = pg_catalog as $$
  select coalesce(jsonb_agg((to_jsonb(i)-'round_id') || jsonb_build_object(
    'original', case when r.blind and r.phase='active' then '[]'::jsonb else i.original end,
    'current_sample', case when i.decision is not null and i.applied_version is null
        and r.phase in ('discussion','closed') and private.dataset_access(r.dataset_id,'admin')
      then (select jsonb_build_object('version',s.version,'text',s.text,'annotations',s.annotations)
        from public.samples s where s.dataset_id=r.dataset_id and s.sample_index=i.sample_index
          and s.deleted_at is null) end,
    'answers',
    coalesce((select jsonb_object_agg(a.reviewer, jsonb_build_object(
      'edited_text',a.edited_text,'annotations',a.annotations,'version',a.version))
      from private.calibration_answers a where a.round_id=r.id and a.sample_index=i.sample_index
      and case when r.phase='active' then a.reviewer=auth.uid()
        else a.reviewer=any(r.submitted) end), '{}')) order by i.sample_index), '[]')
  from private.calibration_rounds r join private.calibration_items i on i.round_id=r.id
  where r.id=p_round and private.dataset_access(r.dataset_id,'reviewer')
    and (r.phase='closed' or auth.uid()=any(r.participants) or
      (r.phase='discussion' and private.dataset_access(r.dataset_id,'admin')));
$$;

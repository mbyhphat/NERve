-- Keep quality_tasks and the original report scopes available for existing clients.
create function public.quality_task_page(p_assignment uuid,p_after integer,p_view text,p_search text)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare task private.assignments;
begin
  select * into task from private.assignments where id=p_assignment and assignee=auth.uid()
    and private.dataset_access(dataset_id,'reviewer');
  if not found then raise exception 'not_allowed'; end if;
  return jsonb_build_object('pending',case when p_after=-1 then (
    select count(*) from private.assignment_items i
    join private.quality_items q on q.batch=task.bulk_id and q.sample=i.sample_id
    join public.samples s on s.id=i.sample_id and s.deleted_at is null
    where i.assignment_id=task.id and auth.uid()=any(q.requested) and nullif(q.feedback,'') is not null
  ) else 0 end, 'rows',(select coalesce(jsonb_agg(t order by t.sample_index),'[]') from (
    select s.sample_index,s.id,s.language,i.checked_at,coalesce(a.revision,0) revision,
      i.checked_at is not null and q.manager is null and s.approved_at is null
        and s.version=coalesce(q.applied_version,q.source_version)
        and (s.locked_until is null or s.locked_until<=now())
        and not auth.uid()=any(q.requested) as can_edit,
      case when auth.uid()=any(q.requested) then q.feedback end feedback,
      jsonb_build_object('text',q.source_text,'annotations',case when q.mode='Blind' then '[]'::jsonb else q.original end) source,
      coalesce(i.quality_draft,a.body) draft
    from private.assignment_items i join public.samples s on s.id=i.sample_id
    join private.quality_items q on q.batch=task.bulk_id and q.sample=s.id
    left join lateral (select * from private.quality_answers where batch=q.batch and sample=q.sample and reviewer=auth.uid()
      order by revision desc limit 1) a on true
    where i.assignment_id=p_assignment and i.sample_index>p_after and s.deleted_at is null
      and case when auth.uid()=any(q.requested) and nullif(q.feedback,'') is not null then 'revision'
        when i.checked_at is null then 'pending' else 'checked' end = p_view
      and (p_search='' or s.id::text=p_search or strpos(q.source_text,p_search)>0
        or strpos('#'||lpad((i.sample_index::bigint+1)::text,greatest(5,length((i.sample_index::bigint+1)::text)),'0'),p_search)>0)
    order by i.sample_index limit 51) t));
end $$;


create function private.check_quality_report(p_batch uuid)
returns void language plpgsql stable security definer set search_path=pg_catalog as $$
declare b private.quality_batches; project uuid;
begin
  select * into b from private.quality_batches where id=p_batch;
  select project_id into project from public.datasets where id=b.dataset_id;
  if not private.has_role(project,'reviewer') or not (private.has_role(project,'admin')
    or auth.uid()=any(private.qc_managers(project,b.config))) then raise exception 'not_allowed'; end if;
end $$;
revoke all on function private.check_quality_report(uuid) from public,anon,authenticated;

create or replace function public.quality_report(p_batch uuid,p_after integer default -1,p_scope text default 'all')
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
begin
  perform private.check_quality_report(p_batch);
  if p_scope='revision' then
    return (select to_jsonb(coalesce(sum(q.version),0)) from private.quality_items q
      where q.batch=p_batch and q.state<>'collecting');
  end if;
  if p_scope='index' then
    return (select coalesce(jsonb_agg(t order by t.sample_index),'[]') from (
      select q.sample,s.sample_index,q.version,q.state,q.reviewers,q.manager,q.audit,q.disputed,q.flagged,
        array(select distinct tag->>'label' from (
          select q.original as tags union all
          select a.body->'annotations' from private.quality_answers a where a.batch=q.batch and a.sample=q.sample
        ) bodies cross join lateral jsonb_array_elements(bodies.tags) tag) labels
      from private.quality_items q join public.samples s on s.id=q.sample
      where q.batch=p_batch and q.state<>'collecting' and (q.state<>'applied' or q.manager is not null)
        and s.sample_index>p_after
      order by s.sample_index limit 200) t);
  end if;
  return (select coalesce(jsonb_agg(t order by t.sample_index),'[]') from (
    select q.*,s.sample_index,s.language,
      case when q.applied_version is not null and q.state<>'applied' then
        jsonb_build_object('text',s.text,'annotations',s.annotations,'version',s.version) end current_sample,
      (select jsonb_agg(case when p_scope='metrics' then jsonb_build_object(
          'reviewer',a.reviewer,'revision',a.revision,'submitted_at',a.submitted_at,
          'body',a.body - case when a.body->>'text'=q.source_text then 'text' else '' end
                        - case when a.body->'annotations'=q.original then 'annotations' else '' end)
        else to_jsonb(a) end order by a.revision,a.reviewer) from private.quality_answers a
        where a.batch=q.batch and a.sample=q.sample and (p_scope<>'metrics' or a.revision=1)) answers,
      case when p_scope='metrics' then '[]'::jsonb else
        (select coalesce(jsonb_agg(h order by h.version),'[]') from private.quality_actions h
        where h.batch=q.batch and h.sample=q.sample) end history
    from private.quality_items q join public.samples s on s.id=q.sample
    where q.batch=p_batch and q.state<>'collecting' and (p_scope='detail' or s.sample_index>p_after)
      and case p_scope when 'detail' then s.sample_index=p_after
        when 'metrics' then q.mode<>'Single'
        when 'agreement' then q.mode<>'Single'
        when 'queue' then q.state<>'applied' or q.manager is not null
        when 'all' then true else false end
    order by s.sample_index limit 200) t);
end $$;

-- Fetch only the latest answers needed for visible comparisons, without notes or history.
create function public.quality_previews(p_batch uuid,p_samples uuid[])
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
begin
  perform private.check_quality_report(p_batch);
  if cardinality(p_samples)>50 then raise exception 'invalid_batch'; end if;
  return (select coalesce(jsonb_agg(t order by t.sample_index),'[]') from (
    select q.sample,s.sample_index,q.reviewers,q.source_text,q.original,s.language,q.source_version,
      (select jsonb_agg(latest) from (
        select distinct on (a.reviewer) a.reviewer,a.body,a.revision from private.quality_answers a
        where a.batch=q.batch and a.sample=q.sample order by a.reviewer,a.revision desc
      ) latest) answers
    from private.quality_items q join public.samples s on s.id=q.sample
    where q.batch=p_batch and q.sample=any(p_samples) and q.state<>'collecting'
      and (q.state<>'applied' or q.manager is not null)) t);
end $$;

revoke all on function public.quality_task_page(uuid,integer,text,text), public.quality_previews(uuid,uuid[]) from public,anon;
grant execute on function public.quality_task_page(uuid,integer,text,text), public.quality_previews(uuid,uuid[]) to authenticated;

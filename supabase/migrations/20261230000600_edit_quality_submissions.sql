-- Only expose whether the assignee can edit, never the audit or peer status.
create or replace function public.quality_tasks(p_assignment uuid,p_after integer default -1)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare task private.assignments;
begin
  select * into task from private.assignments where id=p_assignment and assignee=auth.uid()
    and private.dataset_access(dataset_id,'reviewer');
  if not found then raise exception 'not_allowed'; end if;
  return (select coalesce(jsonb_agg(t order by t.sample_index),'[]') from (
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
    order by i.sample_index limit 200) t);
end $$;

-- An automatic application can be superseded. Keep the original source for agreement reports.
create or replace function private.qc_apply(q private.quality_items, body jsonb, approve boolean)
returns void language plpgsql security definer set search_path=pg_catalog as $$
declare expected integer:=coalesce(q.applied_version,q.source_version);
begin
  update private.quality_items set state='applied',decision=body,applied_at=now(),applied_version=expected+1,
    manager=case when approve then auth.uid() end,version=version+1 where batch=q.batch and sample=q.sample;
  update public.samples set text=body->>'text',annotations=body->'annotations',review_status='completed',
    completed_by=case when cardinality(q.reviewers)=1 then q.reviewers[1] else auth.uid() end,
    completed_at=now(),updated_by=auth.uid(),updated_at=now(),version=version+1,
    approved_by=case when approve then auth.uid() end,approved_at=case when approve then now() end,
    locked_by=null,locked_until=null,lock_token=null
    where id=q.sample and version=expected and deleted_at is null and approved_at is null;
  if not found then raise exception 'stale_version'; end if;
end $$;

drop function public.submit_quality_task(uuid,uuid,integer,jsonb,text,boolean);
create function public.submit_quality_task(p_assignment uuid,p_sample uuid,p_revision integer,p_body jsonb,
 p_flag text default null,p_draft boolean default false,p_edit boolean default false)
returns void language plpgsql security definer set search_path=pg_catalog as $$
declare
  q private.quality_items;
  project uuid;
  rev integer;
  body jsonb;
  mismatch boolean;
  flag text:=nullif(btrim(p_flag),'');
begin
  select t.* into q from private.quality_items t join private.assignments a on t.batch=a.bulk_id
    join private.assignment_items i on i.assignment_id=a.id and i.sample_id=t.sample
    where a.id=p_assignment and a.assignee=auth.uid() and t.sample=p_sample and auth.uid()=any(t.reviewers)
      and private.dataset_access(a.dataset_id,'reviewer') for update of t;
  if not found then raise exception 'not_allowed'; end if;
  if q.manager is not null then raise exception 'sample_approved'; end if;
  select coalesce(max(revision),0) into rev from private.quality_answers
    where batch=q.batch and sample=p_sample and reviewer=auth.uid();
  -- An editor opened before a change request cannot silently answer that request.
  if rev is distinct from p_revision or p_edit is distinct from (rev>0 and not auth.uid()=any(q.requested))
    then raise exception 'stale_version'; end if;
  if p_edit then
    if p_draft or flag is not null then raise exception 'invalid_sample_action'; end if;
    perform 1 from public.samples s where s.id=q.sample and s.deleted_at is null and s.approved_at is null
      and s.version=coalesce(q.applied_version,q.source_version)
      and (s.locked_until is null or s.locked_until<=clock_timestamp()) for update;
    if not found then raise exception 'sample_unavailable'; end if;
  elsif q.state not in ('collecting','revision') then raise exception 'not_allowed';
  end if;
  if jsonb_typeof(p_body->'annotations') is distinct from 'array' or length(flag)>2000 then raise exception 'invalid_sample'; end if;
  select d.project_id into project from public.datasets d join private.quality_batches b on b.dataset_id=d.id where b.id=q.batch;
  body:=private.qc_body(project,p_body,case when q.mode='Blind' then '[]'::jsonb else q.original end);
  if p_draft then
    update private.assignment_items set quality_draft=body where assignment_id=p_assignment and sample_id=p_sample;
    return;
  end if;
  insert into private.quality_answers values(q.batch,p_sample,auth.uid(),rev+1,body,flag,now());
  update private.assignment_items set quality_draft=null,checked_at=coalesce(checked_at,now()),checked_version=q.source_version
    where assignment_id=p_assignment and sample_id=p_sample;
  update private.quality_items set requested=array_remove(requested,auth.uid()), flagged=flagged or flag is not null,
    decision=null,version=version+1 where batch=q.batch and sample=q.sample returning * into q;
  if q.state in ('revision','resubmitted') then
    if q.state='revision' and cardinality(q.requested)=0 then
      update private.quality_items set state='resubmitted' where batch=q.batch and sample=q.sample;
    end if;
    return;
  end if;

  -- Compare the latest submissions, preserving revision 1 for independent agreement metrics.
  select count(distinct private.qc_signature(latest.body))>1 into mismatch from (
    select distinct on (a.reviewer) a.body from private.quality_answers a
      where a.batch=q.batch and a.sample=q.sample order by a.reviewer,a.revision desc
  ) latest having count(*)=cardinality(q.reviewers);
  if not found then return; end if;
  if q.state='review' or mismatch or q.audit or q.flagged then
    update private.quality_items set state='review',disputed=mismatch,ready_at=coalesce(ready_at,now()),applied_at=null
      where batch=q.batch and sample=q.sample;
  else
    perform private.qc_apply(q,body,false);
  end if;
end $$;

revoke all on function public.submit_quality_task(uuid,uuid,integer,jsonb,text,boolean,boolean) from public,anon;
grant execute on function public.submit_quality_task(uuid,uuid,integer,jsonb,text,boolean,boolean) to authenticated;

-- A reopened disagreement may have a different dataset preview from its original source.
create or replace function public.quality_report(p_batch uuid,p_after integer default -1,p_scope text default 'all')
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare b private.quality_batches; project uuid;
begin
  select * into b from private.quality_batches where id=p_batch;
  select project_id into project from public.datasets where id=b.dataset_id;
  if not private.has_role(project,'reviewer') or not (private.has_role(project,'admin')
    or auth.uid()=any(private.qc_managers(project,b.config))) then raise exception 'not_allowed'; end if;
  return (select coalesce(jsonb_agg(t order by t.sample_index),'[]') from (
    select q.*,s.sample_index,s.language,
      case when q.applied_version is not null and q.state<>'applied' then
        jsonb_build_object('text',s.text,'annotations',s.annotations,'version',s.version) end current_sample,
      (select jsonb_agg(a order by a.revision,a.reviewer) from private.quality_answers a
        where a.batch=q.batch and a.sample=q.sample) answers,
      (select coalesce(jsonb_agg(h order by h.version),'[]') from private.quality_actions h
        where h.batch=q.batch and h.sample=q.sample) history
    from private.quality_items q join public.samples s on s.id=q.sample
    where q.batch=b.id and q.state<>'collecting' and s.sample_index>p_after
      and case p_scope when 'agreement' then q.mode<>'Single'
        when 'queue' then q.state<>'applied' or q.manager is not null
        when 'all' then true else false end
    order by s.sample_index limit 200) t);
end $$;

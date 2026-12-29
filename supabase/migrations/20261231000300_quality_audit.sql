-- Aggregate first submissions only. Decisions, revision notes and raw texts stay on the server.
create function public.quality_audit(p_batch uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
begin
  perform private.check_quality_report(p_batch);
  return (
    with items as materialized (
      select q.sample,q.reviewers,q.manager,q.decision,q.disputed,q.ready_at,q.applied_at,
        not q.disputed and not q.flagged as eligible,q.audit,
        exists(select from private.quality_actions h where h.batch=q.batch and h.sample=q.sample
          and h.action='request') as requested
      from private.quality_items q where q.batch=p_batch and q.state<>'collecting'
    ), scores as (
      select i.sample,a.reviewer,i.eligible and i.audit as audited,
        a.body->>'text'=i.decision->>'text' as aligned,
        jsonb_array_length(a.body->'annotations')+jsonb_array_length(i.decision->'annotations') as total,
        (select count(*) from jsonb_array_elements(a.body->'annotations') x
          join jsonb_array_elements(i.decision->'annotations') y on x->'start'=y->'start'
            and x->'end'=y->'end' and x->'label'=y->'label') as matches
      from items i join private.quality_answers a on a.batch=p_batch and a.sample=i.sample and a.revision=1
      where i.manager is not null and i.decision is not null
    ), reviewers as (
      select r.id,count(*) as submitted,count(*) filter (where s.audited) as audited,
        count(*) filter (where s.audited and s.aligned and 2*s.matches=s.total) as passed,
        coalesce(sum(s.matches) filter (where s.audited and s.aligned),0) as matches,
        coalesce(sum(s.total) filter (where s.audited and s.aligned),0) as total,
        count(*) filter (where i.requested and exists(select from private.quality_actions h
          where h.batch=p_batch and h.sample=i.sample and h.action='request'
            and h.details->'reviewers' ? r.id::text)) as requests
      from items i cross join lateral unnest(i.reviewers) r(id)
      left join scores s on s.sample=i.sample and s.reviewer=r.id group by r.id
    )
    select jsonb_build_object('samples',count(*),'reviewed',count(manager),'requested',count(*) filter (where requested),
      'disputed',count(*) filter (where disputed),'resolved',count(manager) filter (where disputed),
      'minutes',avg(extract(epoch from applied_at-ready_at)/60) filter (where manager is not null),
      'eligible',count(*) filter (where eligible),'sampled',count(*) filter (where eligible and audit),
      'approved',count(manager) filter (where eligible and audit and decision is not null),
      'different',(select count(distinct sample) from scores where not aligned or 2*matches<>total),
      'reviewers',coalesce((select jsonb_object_agg(r.id,to_jsonb(r)-'id') from reviewers r),'{}'))
    from items
  );
end $$;
revoke all on function public.quality_audit(uuid) from public,anon;
grant execute on function public.quality_audit(uuid) to authenticated;

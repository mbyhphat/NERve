-- Count labels once per import batch. Edits apply only their net change, in label order.
create table private.dataset_labels (
  dataset_id uuid references public.datasets on delete cascade,
  label text,
  occurrences bigint not null,
  primary key(dataset_id,label)
);
revoke all on private.dataset_labels from public,anon,authenticated;

create function private.count_batch_labels()
returns trigger language plpgsql set search_path=pg_catalog as $$
begin
  insert into private.dataset_labels as counts
    select s.dataset_id,t->>'label',case when tg_op='DELETE' then -count(*) else count(*) end
    from affected s
    cross join lateral jsonb_array_elements(s.annotations) t
    where s.deleted_at is null group by 1,2 order by 1,2
    on conflict(dataset_id,label) do update set occurrences=counts.occurrences+excluded.occurrences;
  return null;
end $$;

create function private.update_label_counts()
returns trigger language plpgsql set search_path=pg_catalog as $$
begin
  insert into private.dataset_labels as counts
    select dataset_id,label,sum(delta) from (
      select old.dataset_id,t->>'label' as label,-1 as delta
        from jsonb_array_elements(old.annotations) t where old.deleted_at is null
      union all
      select new.dataset_id,t->>'label',1
        from jsonb_array_elements(new.annotations) t where new.deleted_at is null
    ) changes group by 1,2 having sum(delta)<>0 order by 1,2
    on conflict(dataset_id,label) do update set occurrences=counts.occurrences+excluded.occurrences;
  return null;
end $$;
revoke all on function private.count_batch_labels(), private.update_label_counts() from public,anon,authenticated;

-- Install and backfill in the same migration transaction. Existing samples remain untouched.
create trigger count_imported_labels after insert on public.samples
  referencing new table as affected for each statement execute function private.count_batch_labels();
create trigger count_edited_labels after update of dataset_id,annotations,deleted_at on public.samples
  for each row when (old.annotations is distinct from new.annotations or old.dataset_id<>new.dataset_id
    or old.deleted_at is distinct from new.deleted_at) execute function private.update_label_counts();
create trigger count_removed_labels after delete on public.samples
  referencing old table as affected for each statement execute function private.count_batch_labels();

insert into private.dataset_labels
  select s.dataset_id,t->>'label',count(*) from public.samples s
  cross join lateral jsonb_array_elements(s.annotations) t where s.deleted_at is null group by 1,2;

create or replace function public.dataset_statistics(p_dataset_id uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
begin
  if not private.dataset_access(p_dataset_id,'viewer') then return null; end if;
  return (
    with counts as (
      select completed_by as reviewer_id,count(*) as total,
        count(*) filter (where review_status='completed') as completed,count(approved_at) as approved
      from public.samples where dataset_id=p_dataset_id and deleted_at is null group by completed_by
    )
    select jsonb_build_object(
      'total',coalesce(sum(total),0),'pending',coalesce(sum(total-completed),0),
      'completed',coalesce(sum(completed),0),'approved',coalesce(sum(approved),0),
      'labels',coalesce((select jsonb_object_agg(label,occurrences)
        from private.dataset_labels where dataset_id=p_dataset_id and occurrences>0),'{}'),
      'reviewers',coalesce(jsonb_agg(jsonb_build_object('reviewer_id',reviewer_id,
        'completed',completed,'approved',approved) order by completed desc,reviewer_id)
        filter (where reviewer_id is not null),'[]'))
    from counts
  );
end $$;

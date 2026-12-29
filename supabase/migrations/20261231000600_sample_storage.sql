-- Keep the physical rows, indexes, foreign keys, policies and audit triggers in place.
-- NULL in an original column now means that it is identical to its current value.
alter table public.samples set schema private;
alter table private.samples alter column original_text drop not null,
  alter column original_annotations drop not null;

-- Preserve each original independently, only on the first change. Existing duplicates
-- can be released on edit without rewriting a live dataset or touching locked rows.
create function private.preserve_sample_source()
returns trigger language plpgsql set search_path=pg_catalog as $$
begin
  new.original_text := nullif(coalesce(old.original_text,old.text),new.text);
  new.original_annotations := nullif(coalesce(old.original_annotations,old.annotations),new.annotations);
  return new;
end $$;
revoke all on function private.preserve_sample_source() from public,anon,authenticated;
create trigger preserve_sample_source before update of text,annotations on private.samples
  for each row execute function private.preserve_sample_source();

-- The simple view remains updatable by the workspace RPCs. Invoker rights keep both
-- membership and QC policies on the underlying table effective for direct reads.
-- Invoker views check every underlying column, including unselected ones.
-- RLS already excludes deleted rows. The real token stays private to the lease RPCs.
grant select (deleted_at) on private.samples to authenticated;
create view public.samples with (security_invoker=true) as
  select id,dataset_id,sample_index,language,coalesce(original_text,text) as original_text,
    coalesce(original_annotations,annotations) as original_annotations,text,annotations,
    review_status,version,locked_by,locked_until,null::uuid as lock_token,updated_by,updated_at,
    completed_by,completed_at,approved_by,approved_at,deleted_at
  from private.samples;
revoke all on public.samples from public,anon,authenticated;
grant select (id, dataset_id, sample_index, language, original_text, original_annotations,
  text, annotations, review_status, version, locked_by, locked_until, updated_by,
  updated_at, completed_by, completed_at, approved_by, approved_at) on public.samples to authenticated;

create or replace function public.import_sample_batch(p_run_id uuid, p_sha256 text, p_offset integer, p_rows jsonb)
returns public.import_runs language plpgsql security definer set search_path = pg_catalog
as $$
declare
  run public.import_runs;
  n integer;
  prior_rows jsonb;
begin
  select * into run from public.import_runs where id = p_run_id for update;
  if not found or not private.has_role(run.project_id, 'admin') then raise exception 'not_allowed'; end if;
  if p_sha256 is distinct from run.file_sha256 then raise exception 'source_changed'; end if;
  if jsonb_typeof(p_rows) is distinct from 'array' then raise exception 'invalid_batch'; end if;
  n := jsonb_array_length(p_rows);
  if n not between 1 and 500 or p_offset is null or p_offset < 0 or p_offset + n > run.sample_count then
    raise exception 'invalid_batch';
  end if;

  -- A retry after a lost response must match the immutable input, even
  -- when a reviewer has since changed or removed the sample.
  if p_offset + n <= run.next_index then
    select jsonb_agg(private.training_row(original_text, language, original_annotations) order by sample_index)
      into prior_rows from public.samples where dataset_id = run.dataset_id
      and sample_index >= p_offset and sample_index < p_offset + n;
    if prior_rows = p_rows then return run; end if;
    raise exception 'batch_content_changed';
  end if;
  if p_offset <> run.next_index then raise exception 'unexpected_offset: %', run.next_index; end if;
  if exists (select from jsonb_array_elements(p_rows) r where
     jsonb_typeof(r -> 'source_text') is distinct from 'string'
     or jsonb_typeof(r -> 'language') is distinct from 'string'
     or jsonb_typeof(r -> 'privacy_mask') is distinct from 'array'
     or r - array['source_text','language','privacy_mask'] <> '{}'::jsonb) then
    raise exception 'invalid_training_row';
  end if;

  with normalized as materialized (
    select p_offset + ord - 1 as idx, r ->> 'language' as lang, r ->> 'source_text' as source,
      private.normalize_annotations(run.project_id, r ->> 'source_text', r -> 'privacy_mask', null) as spans
    from jsonb_array_elements(p_rows) with ordinality as rows(r, ord)
  )
  insert into public.samples(dataset_id, sample_index, language, text, annotations)
    select run.dataset_id, idx, lang, source, spans from normalized;

  update public.import_runs set next_index = next_index + n,
    completed_at = case when next_index + n = sample_count then now() end
    where id = p_run_id returning * into run;

  if run.completed_at is not null then
    insert into public.project_labels(project_id, label)
      select run.project_id, label from private.dataset_labels
      where dataset_id = run.dataset_id and occurrences > 0
      on conflict do nothing;
    update public.datasets set ready_at = now() where id = run.dataset_id;
    insert into public.audit_events(dataset_id, actor_id, action, changes)
      values (run.dataset_id, auth.uid(), 'imported', jsonb_build_object('run_id',run.id,'count',run.sample_count));
  end if;
  return run;
end;
$$;

-- Only these routines read or clear the real lease token.
create or replace function public.open_sample(p_dataset_id uuid, p_sample_id uuid default null)
returns jsonb language plpgsql security definer set search_path = pg_catalog
as $$
declare
  target private.samples;
begin
  if not private.dataset_access(p_dataset_id,'reviewer') then raise exception 'not_allowed'; end if;
  select * into target from private.samples
    where dataset_id = p_dataset_id and deleted_at is null and approved_at is null and not private.qc_reserved(id)
      and (locked_until is null or locked_until <= clock_timestamp())
      and case when p_sample_id is null then review_status = 'pending' else id = p_sample_id end
    order by sample_index limit 1 for update skip locked;
  if not found then
    if p_sample_id is null then return null; end if;
    raise exception 'sample_unavailable';
  end if;
  update private.samples set locked_by = auth.uid(), locked_until = clock_timestamp() + interval '120 seconds',
    lock_token = gen_random_uuid() where id = target.id returning * into target;
  return to_jsonb(target) - array['original_text','original_annotations','deleted_at'];
end;
$$;

create or replace function public.renew_sample_lock(p_sample_id uuid, p_token uuid)
returns timestamptz language plpgsql security definer set search_path = pg_catalog
as $$
declare
  expiry timestamptz;
begin
  update private.samples set locked_until = clock_timestamp() + interval '120 seconds'
    where id = p_sample_id and locked_by = auth.uid() and lock_token = p_token
      and locked_until > clock_timestamp() and private.dataset_access(dataset_id,'reviewer')
    returning locked_until into expiry;
  if not found then raise exception 'lock_required'; end if;
  return expiry;
end;
$$;

create or replace function public.release_sample_lock(p_sample_id uuid, p_token uuid)
returns void language sql security definer set search_path = pg_catalog
as $$
  update private.samples set locked_by = null, locked_until = null, lock_token = null
    where id = p_sample_id and locked_by = auth.uid() and lock_token = p_token;
$$;

create or replace function public.save_sample(
  p_sample_id uuid, p_token uuid, p_version integer, p_text text,
  p_annotations jsonb
)
returns jsonb language plpgsql security definer set search_path = pg_catalog
as $$
declare
  target private.samples;
  project uuid;
  spans jsonb;
begin
  select * into target from private.samples where id = p_sample_id and deleted_at is null for update;
  if not found or not private.dataset_access(target.dataset_id,'reviewer') then raise exception 'not_allowed'; end if;
  if target.approved_at is not null then raise exception 'sample_approved'; end if;
  if target.version is distinct from p_version then raise exception 'stale_version'; end if;
  if target.locked_by is distinct from auth.uid() or target.lock_token is distinct from p_token
     or target.locked_until is null or target.locked_until <= clock_timestamp() then
    raise exception 'lock_required';
  end if;
  select project_id into project from public.datasets where id = target.dataset_id;
  spans := private.normalize_annotations(project, p_text, p_annotations, target.annotations);
  -- Completing an unchanged review only ends the editing session.
  if target.review_status = 'completed' and target.text = p_text and target.annotations = spans then
    update private.samples set locked_by = null, locked_until = null, lock_token = null
      where id = p_sample_id returning * into target;
  else
    update private.samples set text = p_text, annotations = spans, review_status = 'completed',
      updated_by = auth.uid(), updated_at = now(), version = version + 1,
      completed_at = now(),
      completed_by = auth.uid(),
      locked_by = null, locked_until = null, lock_token = null
      where id = p_sample_id returning * into target;
  end if;
  return to_jsonb(target) - array['original_text','original_annotations','lock_token','deleted_at'];
end;
$$;

create or replace function public.manage_sample(p_sample_id uuid, p_version integer, p_action text)
returns integer language plpgsql security definer set search_path = pg_catalog
as $$
declare
  target private.samples;
begin
  select * into target from private.samples where id = p_sample_id and deleted_at is null for update;
  if not found or not private.dataset_access(target.dataset_id,'admin') then raise exception 'not_allowed'; end if;
  if target.version is distinct from p_version then raise exception 'stale_version'; end if;
  if target.locked_until > clock_timestamp() then raise exception 'sample_busy'; end if;
  if p_action = 'approve' and target.approved_at is null and target.review_status = 'completed' then
    update private.samples set approved_by = auth.uid(), approved_at = now(), version = version + 1,
      locked_by = null, locked_until = null, lock_token = null where id = p_sample_id;
  elsif p_action = 'unlock' and target.approved_at is not null then
    update private.samples set approved_by = null, approved_at = null, version = version + 1 where id = p_sample_id;
  elsif p_action = 'delete' and target.approved_at is null then
    update private.samples set deleted_at = now(), version = version + 1,
      locked_by = null, locked_until = null, lock_token = null where id = p_sample_id;
  else
    raise exception 'invalid_sample_action';
  end if;
  return target.version + 1;
end;
$$;

create or replace function public.manage_open_sample(p_sample_id uuid, p_token uuid, p_version integer, p_action text)
returns integer language plpgsql security definer set search_path = pg_catalog
as $$
begin
  perform 1 from private.samples
    where id = p_sample_id and deleted_at is null and private.dataset_access(dataset_id, 'admin')
      and locked_by = auth.uid() and lock_token = p_token and locked_until > clock_timestamp()
    for update;
  if not found then raise exception 'lock_required'; end if;
  perform public.release_sample_lock(p_sample_id, p_token);
  return public.manage_sample(p_sample_id, p_version, p_action);
end;
$$;

create or replace function private.qc_apply(q private.quality_items, body jsonb, approve boolean)
returns void language plpgsql security definer set search_path=pg_catalog as $$
declare expected integer:=coalesce(q.applied_version,q.source_version);
begin
  update private.quality_items set state='applied',decision=body,applied_at=now(),applied_version=expected+1,
    manager=case when approve then auth.uid() end,version=version+1 where batch=q.batch and sample=q.sample;
  update private.samples set text=body->>'text',annotations=body->'annotations',review_status='completed',
    completed_by=case when cardinality(q.reviewers)=1 then q.reviewers[1] else auth.uid() end,
    completed_at=now(),updated_by=auth.uid(),updated_at=now(),version=version+1,
    approved_by=case when approve then auth.uid() end,approved_at=case when approve then now() end,
    locked_by=null,locked_until=null,lock_token=null
    where id=q.sample and version=expected and deleted_at is null and approved_at is null;
  if not found then raise exception 'stale_version'; end if;
end $$;

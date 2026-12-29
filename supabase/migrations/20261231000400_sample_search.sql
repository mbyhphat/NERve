-- The index expression matches the literal, case-insensitive review filters.
create schema if not exists extensions;
create extension if not exists pg_trgm with schema extensions;

-- Existing Supabase installations can have pg_trgm in another schema.
do $$
declare ext_schema name;
begin
  select n.nspname into ext_schema from pg_extension e join pg_namespace n on n.oid=e.extnamespace
    where e.extname='pg_trgm';
  execute format('create index samples_text_search on public.samples using gin
    (lower(text) %I.gin_trgm_ops) with (gin_pending_list_limit=256)
    where deleted_at is null', ext_schema);
end $$;

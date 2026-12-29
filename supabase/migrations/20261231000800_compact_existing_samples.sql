-- NULL represents an exact copy of the current field in the public samples view.
-- Leave live leases, reserved QC work and soft-deleted records untouched.
do $$
declare
  cursor_id uuid;
  last_id uuid;
begin
  loop
    with page as materialized (
      select s.id from private.samples s
      where (cursor_id is null or s.id > cursor_id)
        and s.deleted_at is null
        and (s.locked_until is null or s.locked_until <= statement_timestamp())
        and (s.original_text = s.text or s.original_annotations = s.annotations)
        and not exists (select from private.quality_items q where q.sample=s.id and q.state<>'applied')
      order by s.id limit 500 for update of s skip locked
    ), compacted as (
      update private.samples s
        set original_text = nullif(s.original_text,s.text),
            original_annotations = nullif(s.original_annotations,s.annotations)
        from page where s.id=page.id returning s.id
    )
    select id into last_id from compacted order by id desc limit 1;
    exit when not found;
    cursor_id := last_id;
  end loop;
end $$;

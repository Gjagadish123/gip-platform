-- A sold plot's due amount (client, 26 Nov 2026): what the buyer still owes, in whole rupees. Entered (optionally) when a
-- unit is marked Sold Out and updated from its sheet; kept only while the unit is Sold Out, like mortgaged_to and
-- document_no are kept only for their statuses. ADMIN ONLY: anon reads units through column grants, and this column is
-- not granted, so the website and the live layouts can never select it; the live broadcast names its own fields.

alter table public.units add column due_amount bigint check (due_amount >= 0);
comment on column public.units.due_amount is 'Rupees still due on a Sold Out unit (admin only, never public).';

-- Status history: undo puts the due amount back with the rest of the status fields.
create or replace function private.log_unit_status()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if current_setting('gip.skip_history', true) = 'on' then
    return null;
  end if;
  insert into public.unit_status_events (unit_id, from_status, to_status, note, batch_id, prev)
  values (
    new.id,
    case when tg_op = 'UPDATE' then old.status end,
    new.status,
    new.status_note,
    nullif(current_setting('gip.batch_id', true), ''),
    case when tg_op = 'UPDATE' then jsonb_build_object(
      'status', old.status, 'status_date', old.status_date, 'status_note', old.status_note,
      'mortgaged_to', old.mortgaged_to, 'document_no', old.document_no, 'sample', old.sample,
      'due_amount', old.due_amount
    ) end
  );
  return null;
end
$$;

create or replace function private.insert_units(p_project_id text, p_units jsonb, p_with_history boolean)
returns void
language plpgsql
set search_path = ''
as $$
declare
  skip text := current_setting('gip.skip_history', true);
begin
  if p_with_history then
    perform set_config('gip.skip_history', 'on', true);
  end if;
  with added as (
    insert into public.units (
      project_id, number, block, area, width_ft, depth_ft, facing, facing2, road_width_ft, road_width2_ft, corner,
      built_up_area_sqft, bedrooms, tower, floor, bhk, carpet_area_sqft, price,
      status, status_date, status_note, mortgaged_to, document_no, sample, due_amount
    )
    select
      p_project_id, r.number, r.block, r.area, r.width_ft, r.depth_ft, r.facing, r.facing2, r.road_width_ft,
      r.road_width2_ft, r.corner, r.built_up_area_sqft, r.bedrooms, r.tower, r.floor, r.bhk, r.carpet_area_sqft,
      r.price, coalesce(r.status, 'available'), r.status_date, r.status_note, r.mortgaged_to, r.document_no,
      coalesce(r.sample, false), case when r.status = 'sold_out' then r.due_amount end
    from jsonb_array_elements(p_units) x
    cross join lateral jsonb_populate_record(null::public.units, x) r
    returning id, number
  )
  insert into public.unit_status_events (unit_id, from_status, to_status, at, actor_id, actor_name, note, batch_id, prev)
  select
    a.id, (h ->> 'from')::public.unit_status, (h ->> 'to')::public.unit_status, coalesce((h ->> 'at')::timestamptz, now()),
    null, coalesce(h ->> 'by', private.actor_name()), h ->> 'note', h ->> 'batchId',
    coalesce(nullif(h -> 'prev', 'null'), case when h ->> 'from' is not null then jsonb_build_object('status', h ->> 'from') end)
  from added a
  join jsonb_array_elements(p_units) x on x ->> 'number' = a.number
  cross join lateral jsonb_array_elements(coalesce(x -> 'history', '[]')) h
  where p_with_history;
  perform set_config('gip.skip_history', coalesce(skip, ''), true);
end
$$;

create or replace function public.save_unit(p_project_id text, p_unit jsonb, p_message text default null)
returns void
language plpgsql
set search_path = ''
as $$
begin
  perform set_config('gip.batch_id', '', true); -- a single edit is not part of any batch
  if p_unit ? 'number_was' then
    -- Stale screen first (40001), then the note the change needs (23514).
    if not exists (
      select 1 from public.units u
      where u.project_id = p_project_id and u.number = p_unit ->> 'number_was'
        and u.status = (p_unit ->> 'status_was')::public.unit_status
    ) then
      raise exception 'Unit % was changed or removed by another admin, so make the change again', p_unit ->> 'number_was'
        using errcode = '40001';
    end if;
    if (p_unit ->> 'status') is distinct from (p_unit ->> 'status_was')
      and ((p_unit ->> 'status_was') = 'registered' or ((p_unit ->> 'status_was') = 'sold_out' and (p_unit ->> 'status') = 'available'))
      and nullif(btrim(p_unit ->> 'status_note'), '') is null
    then
      raise exception 'Add a note: undoing a registration or putting a sold unit back on sale needs one'
        using errcode = '23514';
    end if;
    update public.units u set (
      number, block, area, width_ft, depth_ft, facing, facing2, road_width_ft, road_width2_ft, corner,
      built_up_area_sqft, bedrooms, tower, floor, bhk, carpet_area_sqft, price,
      status, status_date, status_note, mortgaged_to, document_no, sample, due_amount
    ) = (
      r.number, r.block, r.area, r.width_ft, r.depth_ft, r.facing, r.facing2, r.road_width_ft, r.road_width2_ft, r.corner,
      r.built_up_area_sqft, r.bedrooms, r.tower, r.floor, r.bhk, r.carpet_area_sqft, r.price,
      r.status, r.status_date, r.status_note, r.mortgaged_to, r.document_no, coalesce(r.sample, false),
      case when r.status = 'sold_out' then r.due_amount end
    )
    from jsonb_populate_record(null::public.units, p_unit) r
    where u.project_id = p_project_id and u.number = p_unit ->> 'number_was'
      and u.status = (p_unit ->> 'status_was')::public.unit_status;
    if not found then
      raise exception 'Unit % was changed or removed by another admin, so make the change again', p_unit ->> 'number_was'
        using errcode = '40001';
    end if;
  else
    perform private.insert_units(p_project_id, jsonb_build_array(p_unit), false);
  end if;
  if p_message is not null then
    insert into public.activity (project_id, kind, message, unit_numbers, to_status)
    values (p_project_id, 'status', p_message, array[p_unit ->> 'number'], (p_unit ->> 'status')::public.unit_status);
    perform private.touch_inventory(p_project_id);
  end if;
end
$$;

-- The bulk status change gains the due amount (applied to each unit marked Sold Out; kept if none is given).
drop function public.set_unit_statuses(text, text[], public.unit_status, text, text, text, date, text, text, public.unit_status[]);
create function public.set_unit_statuses(
  p_project_id text, p_numbers text[], p_to public.unit_status, p_batch_id text, p_message text,
  p_note text default null, p_date date default null, p_mortgaged_to text default null, p_document_no text default null,
  p_from public.unit_status[] default null, p_due_amount bigint default null
)
returns integer
language plpgsql
set search_path = ''
as $$
declare
  changed text[];
begin
  -- Only units this call would change (a stale screen is answered below with 40001, not with a note request).
  if nullif(btrim(p_note), '') is null and exists (
    select 1 from public.units u
    join unnest(p_numbers, p_from) as seen(number, status) on u.number = seen.number
    where u.project_id = p_project_id and u.status <> p_to and (seen.status is null or u.status = seen.status)
      and (u.status = 'registered' or (u.status = 'sold_out' and p_to = 'available'))
  ) then
    raise exception 'Add a note: undoing a registration or putting a sold unit back on sale needs one'
      using errcode = '23514';
  end if;
  perform set_config('gip.batch_id', p_batch_id, true);
  with upd as (
    update public.units u set
      status = p_to,
      status_date = coalesce(p_date, private.today_ist()),
      status_note = nullif(btrim(p_note), ''),
      mortgaged_to = case when p_to = 'mortgaged' then coalesce(p_mortgaged_to, u.mortgaged_to) end,
      document_no = case when p_to = 'registered' then coalesce(p_document_no, u.document_no) end,
      due_amount = case when p_to = 'sold_out' then coalesce(p_due_amount, u.due_amount) end,
      sample = false
    from unnest(p_numbers, p_from) as seen(number, status)
    where u.project_id = p_project_id and u.number = seen.number and u.status <> p_to
      and (seen.status is null or u.status = seen.status)
    returning u.number
  )
  select array_agg(number) into changed from upd;
  if p_from is not null and exists (
    select 1 from unnest(p_numbers) n(number)
    where n.number <> all (coalesce(changed, '{}'))
      and not exists (select 1 from public.units u where u.project_id = p_project_id and u.number = n.number and u.status = p_to)
  ) then
    raise exception 'Some of these units were changed or removed by another admin, so make the change again'
      using errcode = '40001';
  end if;
  if changed is null then
    return 0;
  end if;
  insert into public.activity (project_id, kind, message, batch_id, unit_numbers, to_status)
  values (p_project_id, 'status', p_message, p_batch_id, changed, p_to);
  perform private.touch_inventory(p_project_id);
  return cardinality(changed);
end
$$;
revoke all on function public.set_unit_statuses(text, text[], public.unit_status, text, text, text, date, text, text, public.unit_status[], bigint) from public, anon;
grant execute on function public.set_unit_statuses(text, text[], public.unit_status, text, text, text, date, text, text, public.unit_status[], bigint) to authenticated, service_role;

create or replace function public.undo_batch(
  p_batch_id text, p_project_id text, p_add jsonb default null, p_remove text[] default null,
  p_remove_from public.unit_status[] default null
)
returns void
language plpgsql
set search_path = ''
as $$
declare
  skip text := current_setting('gip.skip_history', true);
begin
  if p_add is not null or p_remove is not null then
    perform private.assert_seen(p_project_id, p_remove, p_remove_from);
    delete from public.units u where u.project_id = p_project_id and u.number = any (coalesce(p_remove, '{}'));
    perform private.insert_units(p_project_id, coalesce(p_add, '[]'), true);
  else
    perform set_config('gip.skip_history', 'on', true);
    with latest as (
      select distinct on (e.unit_id) e.id, e.unit_id, e.batch_id, e.prev
      from public.unit_status_events e
      join public.units u on u.id = e.unit_id
      where u.project_id = p_project_id
      order by e.unit_id, e.at desc, e.id desc
    ), reverted as (
      update public.units u set
        status = (l.prev ->> 'status')::public.unit_status,
        status_date = (l.prev ->> 'status_date')::date,
        status_note = l.prev ->> 'status_note',
        mortgaged_to = l.prev ->> 'mortgaged_to',
        document_no = l.prev ->> 'document_no',
        due_amount = (l.prev ->> 'due_amount')::bigint,
        sample = coalesce((l.prev ->> 'sample')::boolean, false)
      from latest l
      where l.unit_id = u.id and l.batch_id = p_batch_id and l.prev is not null
      returning l.id
    )
    delete from public.unit_status_events e using reverted r where e.id = r.id;
    perform set_config('gip.skip_history', coalesce(skip, ''), true);
  end if;
  delete from public.activity where batch_id = p_batch_id;
  perform private.touch_inventory(p_project_id);
end
$$;

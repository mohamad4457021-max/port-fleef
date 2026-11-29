-- Central transaction engine / phase 1. Requires live guards, 021 and 022.
-- Every accepted central save (including employee request RPC) uses this path.
-- No new independent ledger, no client changes. V1 remains authoritative.
begin;
set local lock_timeout='5s';
lock table public.portfleet_state in share row exclusive mode;
create table portfleet_guard.central_commit (
 owner_id uuid not null references public.portfleet_owner(user_id),
 revision bigint not null check(revision>0),
 actor_id uuid,
 committed_at timestamptz not null default clock_timestamp(),
 changed_sections text[] not null,
 initial_opening boolean not null,
 primary key(owner_id,revision)
);
alter table portfleet_guard.central_commit enable row level security;
revoke all on portfleet_guard.central_commit from public,anon,authenticated;
create trigger central_commit_append_only before update or delete or truncate on portfleet_guard.central_commit
for each statement execute function portfleet_v2.reject_audit_mutation();
create function portfleet_guard.central_transaction_after_write()
returns trigger language plpgsql security invoker set search_path='' as $$
declare
 prior jsonb:='{}'::jsonb;
 k text;
 changed text[]:='{}';
 initial_opening boolean;
 local_day date:=(now() at time zone 'Asia/Damascus')::date;
begin
 if tg_op='UPDATE' then prior:=old.snapshot;end if;
 if not exists(select 1 from portfleet_v2.projection_status p
 where p.owner_id=new.owner_id and p.state='ready' and p.projected_revision=new.revision and p.source_revision=new.revision) then
  raise exception 'CENTRAL_PROJECTION_NOT_READY' using errcode='40001';
 end if;
 -- Empty workspace can import historical opening balances (legacy backup).
 initial_opening:=not exists(select 1 from unnest(array['assets','staff','requests','assignments','cranes','fuel','work','plans','parts','moves','oils']) t(section)
 where jsonb_array_length(coalesce(prior->t.section,'[]'::jsonb))>0);
 foreach k in array array['assets','staff','requests','assignments','cranes','fuel','work','plans','parts','moves','oils','audit'] loop
  if coalesce(prior->k,'[]'::jsonb) is distinct from new.snapshot->k then changed:=array_append(changed,k);end if;
 end loop;
 -- Historical movement payloads cannot be silently edited under an existing ID.
 -- Explicit removal remains supported for existing application deletion workflows.
 foreach k in array array['fuel','moves','oils'] loop
  if exists(select 1 from jsonb_array_elements(coalesce(prior->k,'[]'::jsonb)) o(v)
  join jsonb_array_elements(new.snapshot->k) n(v) on n.v->>'id'=o.v->>'id'
  where n.v is distinct from o.v) then
   raise exception 'CENTRAL_MOVEMENT_EDIT_FORBIDDEN' using errcode='22023';
  end if;
 end loop;
 -- Non-decreasing asset meter, including across batches of offline changes.
 if exists(select 1 from portfleet_v2.assets a
 join jsonb_array_elements(coalesce(prior->'assets','[]'::jsonb)) o(v) on o.v->>'id'=a.record_id
 where a.owner_id=new.owner_id and a.meter<(o.v->>'meter')::numeric) then
  raise exception 'CENTRAL_METER_REGRESSION' using errcode='22023';
 end if;
 -- New fuel issues: quantity, tank limit, date and final meter; historical stock
 -- non-negativity is already checked by the atomic projection stage.
 if exists(select 1 from portfleet_v2.fuel f
 left join portfleet_v2.assets a on a.owner_id=f.owner_id and a.record_id=f.asset_id
 where f.owner_id=new.owner_id
 and not exists(select 1 from jsonb_array_elements(coalesce(prior->'fuel','[]'::jsonb)) o(v) where o.v->>'id'=f.record_id)
 and (not isfinite(f.movement_date) or f.movement_date>local_day
 or (f.kind='صرف' and (a.record_id is null or (a.tank>0 and f.qty>a.tank) or f.meter>a.meter))
 or (f.kind='استلام' and f.meter<>0))) then
  raise exception 'CENTRAL_FUEL_INVALID' using errcode='22023';
 end if;
 -- Validate new oil entries against the same asset meter and next-service date.
 if exists(select 1 from portfleet_v2.oils f
 join portfleet_v2.assets a on a.owner_id=f.owner_id and a.record_id=f.asset_id
 where f.owner_id=new.owner_id
 and not exists(select 1 from jsonb_array_elements(coalesce(prior->'oils','[]'::jsonb)) o(v) where o.v->>'id'=f.record_id)
 and (not isfinite(f.changed_on) or f.changed_on>local_day or f.meter>a.meter
 or (coalesce(f.payload->>'nextDate','')<>'' and
 (not isfinite((f.payload->>'nextDate')::date) or (f.payload->>'nextDate')::date<=f.changed_on)))) then
  raise exception 'CENTRAL_OIL_INVALID' using errcode='22023';
 end if;
 -- Stock quantity must equal opening quantity plus the difference between the
 -- old and new movement totals. This supports receipts, issues, and reversals
 -- of deleted records without double-counting historical movements.
 if not initial_opening and exists(
 with old_parts as (
 select v->>'id' id,(v->>'qty')::numeric qty from jsonb_array_elements(coalesce(prior->'parts','[]'::jsonb)) x(v)
 ), old_moves as (
 select v->>'part' id,sum(case when v->>'kind'='استلام' then (v->>'qty')::numeric else -(v->>'qty')::numeric end) qty
 from jsonb_array_elements(coalesce(prior->'moves','[]'::jsonb)) x(v) group by 1
 ), new_moves as (
 select part_id id,sum(case when kind='استلام' then qty else -qty end) qty
 from portfleet_v2.moves where owner_id=new.owner_id group by part_id
 ), balances as (
 select coalesce(p.record_id,o.id) id,coalesce(p.qty,0) actual,coalesce(o.qty,0)+coalesce(n.qty,0)-coalesce(m.qty,0) expected
 from (select record_id,qty from portfleet_v2.parts where owner_id=new.owner_id) p
 full join old_parts o on o.id=p.record_id
 left join old_moves m on m.id=coalesce(p.record_id,o.id)
 left join new_moves n on n.id=coalesce(p.record_id,o.id)
 )
 select 1 from balances where abs(actual-expected)>0.00000001+0.000000000000001*greatest(abs(actual),abs(expected))
 ) then raise exception 'CENTRAL_STOCK_BALANCE_MISMATCH' using errcode='22023';end if;
 -- New issues must link compatible parts and work. Final closed/inspection
 -- status is permitted for offline batches, but not a previously closed job
 -- unless explicitly importing a first historical snapshot.
 if exists(select 1 from portfleet_v2.moves m
 join portfleet_v2.parts p on p.owner_id=m.owner_id and p.record_id=m.part_id
 left join portfleet_v2.work w on w.owner_id=m.owner_id and w.record_id=m.work_id
 left join portfleet_v2.assets a on a.owner_id=w.owner_id and a.record_id=w.asset_id
 where m.owner_id=new.owner_id and not exists(select 1 from jsonb_array_elements(coalesce(prior->'moves','[]'::jsonb)) o(v) where o.v->>'id'=m.record_id)
 and (not isfinite(m.movement_date) or m.movement_date>local_day or m.unit_cost<>p.unit_cost
 or (m.kind='صرف' and (w.record_id is null or p.payload->>'compat' is distinct from a.kind
 or w.status not in ('معتمد','قيد الإصلاح','بانتظار الفحص','مغلق')
 or (not initial_opening and exists(select 1 from jsonb_array_elements(coalesce(prior->'work','[]'::jsonb)) o(v) where o.v->>'id'=w.record_id and o.v->>'status'='مغلق')))))) then
 raise exception 'CENTRAL_INVENTORY_INVALID' using errcode='22023';end if;
 insert into portfleet_guard.central_commit(owner_id,revision,actor_id,changed_sections,initial_opening)
 values(new.owner_id,new.revision,auth.uid(),changed,initial_opening);
 return new;
end $$;
revoke all on function portfleet_guard.central_transaction_after_write() from public,anon,authenticated;
-- Trigger name sorts after the existing V2 projection trigger.
create trigger portfleet_zz_central_transaction after insert or update of snapshot,revision on public.portfleet_state
for each row execute function portfleet_guard.central_transaction_after_write();
commit;

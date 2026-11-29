-- V1 remains the ONLY writable central operational source during compatibility mode.
-- V2 is a private, disposable relational projection, not a second business ledger.
-- Deploy AFTER 019 and the live integrity/archive guards. Not a production cutover.
-- Requires empty V2 overlays. Never delete original V1 records.
begin;
set local lock_timeout='5s';
lock table public.portfleet_state in share row exclusive mode;
lock table portfleet_v2.api_workspace, portfleet_v2.api_grant, portfleet_v2.server_audit, portfleet_v2.fuel_transaction, portfleet_v2.inventory_transaction, portfleet_v2.maintenance_transition, portfleet_v2.request_decision, portfleet_v2.crane_registration, portfleet_v2.trip_event, portfleet_v2.assignment_new, portfleet_v2.assignment_end in share row exclusive mode;
do $$ begin
 if exists(select 1 from portfleet_v2.api_workspace)
 or exists(select 1 from portfleet_v2.api_grant)
 or exists(select 1 from portfleet_v2.server_audit)
 or exists(select 1 from portfleet_v2.fuel_transaction)
 or exists(select 1 from portfleet_v2.inventory_transaction)
 or exists(select 1 from portfleet_v2.maintenance_transition)
 or exists(select 1 from portfleet_v2.request_decision)
 or exists(select 1 from portfleet_v2.crane_registration)
 or exists(select 1 from portfleet_v2.trip_event)
 or exists(select 1 from portfleet_v2.assignment_new)
 or exists(select 1 from portfleet_v2.assignment_end)
 then raise exception 'INDEPENDENT_V2_DATA_EXISTS'; end if;
end $$;
create table portfleet_v2.projection_status (
 owner_id uuid primary key references public.portfleet_owner(user_id),
 source_revision bigint not null check(source_revision>0),
 projected_revision bigint,
 state text not null check(state in ('ready','stale')),
 error_state text,
 checked_at timestamptz not null default clock_timestamp(),
 check ((state='ready' and projected_revision=source_revision and error_state is null)
 or (state='stale' and error_state is not null and (projected_revision is null or projected_revision<=source_revision)))
);
alter table portfleet_v2.projection_status enable row level security;
revoke all on portfleet_v2.projection_status from public,anon,authenticated;
-- Deliberately disallow independent V2 ledger writes until a future controlled cutover.
create function portfleet_v2.reject_independent_write()
returns trigger language plpgsql security invoker set search_path='' as $$
begin raise exception 'V1_AUTHORITATIVE_V2_PROJECTION_ONLY' using errcode='55000';end $$;
revoke all on function portfleet_v2.reject_independent_write() from public,anon,authenticated;
create trigger single_source_write_guard before insert or update on portfleet_v2.api_workspace for each statement execute function portfleet_v2.reject_independent_write();
create trigger single_source_write_guard before insert or update on portfleet_v2.api_grant for each statement execute function portfleet_v2.reject_independent_write();
create trigger single_source_write_guard before insert on portfleet_v2.server_audit for each statement execute function portfleet_v2.reject_independent_write();
create trigger single_source_write_guard before insert on portfleet_v2.fuel_transaction for each statement execute function portfleet_v2.reject_independent_write();
create trigger single_source_write_guard before insert on portfleet_v2.inventory_transaction for each statement execute function portfleet_v2.reject_independent_write();
create trigger single_source_write_guard before insert on portfleet_v2.maintenance_transition for each statement execute function portfleet_v2.reject_independent_write();
create trigger single_source_write_guard before insert on portfleet_v2.request_decision for each statement execute function portfleet_v2.reject_independent_write();
create trigger single_source_write_guard before insert on portfleet_v2.crane_registration for each statement execute function portfleet_v2.reject_independent_write();
create trigger single_source_write_guard before insert on portfleet_v2.trip_event for each statement execute function portfleet_v2.reject_independent_write();
create trigger single_source_write_guard before insert on portfleet_v2.assignment_new for each statement execute function portfleet_v2.reject_independent_write();
create trigger single_source_write_guard before insert on portfleet_v2.assignment_end for each statement execute function portfleet_v2.reject_independent_write();
-- Serialized per owner. A failed rebuild rolls back ONLY derived-table changes;
-- the existing V1 application remains available and the last good projection is retained.
-- Existing V2 transaction engines already reject a mismatched source_revision.
create function portfleet_v2.refresh_projection(p_owner uuid)
returns text language plpgsql security invoker set search_path='' as $$
declare r bigint; old_r bigint; failure text; new_state text;
begin
 select revision into r from public.portfleet_state where owner_id=p_owner for update;
 if not found then raise exception 'SOURCE_NOT_FOUND'; end if;
 select source_revision into old_r from portfleet_v2.workspace where owner_id=p_owner for update;
 begin
  if exists(select 1 from portfleet_v2.preflight(p_owner)) then
   raise exception 'PROJECTION_PREFLIGHT_FAILED' using errcode='22023';
  end if;
  if exists(select 1 from portfleet_v2.api_workspace where owner_id=p_owner)
  or exists(select 1 from portfleet_v2.api_grant where owner_id=p_owner)
  or exists(select 1 from portfleet_v2.server_audit where owner_id=p_owner)
  or exists(select 1 from portfleet_v2.fuel_transaction where owner_id=p_owner)
  or exists(select 1 from portfleet_v2.inventory_transaction where owner_id=p_owner)
  or exists(select 1 from portfleet_v2.maintenance_transition where owner_id=p_owner)
  or exists(select 1 from portfleet_v2.request_decision where owner_id=p_owner)
  or exists(select 1 from portfleet_v2.crane_registration where owner_id=p_owner)
  or exists(select 1 from portfleet_v2.trip_event where owner_id=p_owner)
  or exists(select 1 from portfleet_v2.assignment_new where owner_id=p_owner)
  or exists(select 1 from portfleet_v2.assignment_end where owner_id=p_owner)
  then raise exception 'INDEPENDENT_V2_DATA_EXISTS' using errcode='55000';end if;
  -- Only private derived rows, with original V1 snapshot and archive untouched.
  delete from portfleet_v2.moves where owner_id=p_owner;
  delete from portfleet_v2.oils where owner_id=p_owner;
  delete from portfleet_v2.fuel where owner_id=p_owner;
  delete from portfleet_v2.cranes where owner_id=p_owner;
  delete from portfleet_v2.requests where owner_id=p_owner;
  delete from portfleet_v2.assignments where owner_id=p_owner;
  delete from portfleet_v2.work where owner_id=p_owner;
  delete from portfleet_v2.plans where owner_id=p_owner;
  delete from portfleet_v2.parts where owner_id=p_owner;
  delete from portfleet_v2.staff where owner_id=p_owner;
  delete from portfleet_v2.assets where owner_id=p_owner;
  delete from portfleet_v2.audit where owner_id=p_owner;
  delete from portfleet_v2.workspace where owner_id=p_owner;
  perform portfleet_v2.stage_owner(p_owner,r);
  if (select count(*) from portfleet_v2.verify_owner(p_owner) where exact_match)<>12 then
   raise exception 'PROJECTION_RECONCILIATION_FAILED';
  end if;
  new_state:='ready';
 exception when others then
  failure:=sqlstate;
  new_state:='stale';
 end;
 insert into portfleet_v2.projection_status(owner_id,source_revision,projected_revision,state,error_state,checked_at)
 values(p_owner,r,case when new_state='ready' then r else old_r end,new_state,failure,clock_timestamp())
 on conflict(owner_id) do update set source_revision=excluded.source_revision,projected_revision=excluded.projected_revision,state=excluded.state,error_state=excluded.error_state,checked_at=excluded.checked_at;
 return new_state;
end $$;
revoke all on function portfleet_v2.refresh_projection(uuid) from public,anon,authenticated;
create function portfleet_v2.source_projection_after_write()
returns trigger language plpgsql security invoker set search_path='' as $$
begin
 perform portfleet_v2.refresh_projection(new.owner_id);
 return new;
end $$;
revoke all on function portfleet_v2.source_projection_after_write() from public,anon,authenticated;
create trigger portfleet_v2_refresh_after_source_write after insert or update of snapshot,revision on public.portfleet_state for each row execute function portfleet_v2.source_projection_after_write();
-- Deployment must begin synchronized; do not activate a broken projection.
do $$ declare x record; begin
 for x in select owner_id from public.portfleet_state loop
  if portfleet_v2.refresh_projection(x.owner_id)<>'ready' then raise exception 'INITIAL_PROJECTION_FAILED';end if;
 end loop;
end $$;
commit;

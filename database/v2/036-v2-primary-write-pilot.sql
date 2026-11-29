-- V2-first write pilot. Installed in V1 mode. Do not activate production
-- until staff writers, independent backup and authenticated device tests pass.
-- One transaction prepares relational data, then mirrors V1 for compatibility.
begin;
set local lock_timeout='5s';
lock table public.portfleet_state in share row exclusive mode;
create table portfleet_v2.authority_control(
 owner_id uuid primary key references public.portfleet_owner(user_id),
 mode text not null check(mode in ('v1','v2')),
 switched_at timestamptz not null default clock_timestamp()
);
alter table portfleet_v2.authority_control enable row level security;
revoke all on portfleet_v2.authority_control from public,anon,authenticated;
insert into portfleet_v2.authority_control(owner_id,mode) select owner_id,'v1' from public.portfleet_state;
create table portfleet_v2.authority_history(
 id bigint generated always as identity primary key,
 owner_id uuid not null references public.portfleet_owner(user_id),
 previous_mode text not null check(previous_mode in ('v1','v2')),
 new_mode text not null check(new_mode in ('v1','v2')),
 revision bigint not null,
 snapshot_digest text not null,
 changed_at timestamptz not null default clock_timestamp()
);
alter table portfleet_v2.authority_history enable row level security;
revoke all on portfleet_v2.authority_history from public,anon,authenticated;
create index authority_history_owner_idx on portfleet_v2.authority_history(owner_id,id);
create trigger authority_history_append_only before update or delete or truncate on portfleet_v2.authority_history for each statement execute function portfleet_v2.reject_audit_mutation();
create function portfleet_v2.write_authority(p_owner uuid)
returns text language sql security invoker set search_path='' as $$
 select coalesce((select mode from portfleet_v2.authority_control where owner_id=p_owner),'v1')
$$;
revoke all on function portfleet_v2.write_authority(uuid) from public,anon,authenticated;
create function portfleet_v2.reconstruct_snapshot(p_owner uuid,p_metadata jsonb)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare k text; rows jsonb; result jsonb:=p_metadata-array['assets','staff','parts','plans','work','requests','assignments','cranes','fuel','moves','oils','audit'];
begin
 foreach k in array array['assets','staff','parts','plans','work','requests','assignments','cranes','fuel','moves','oils','audit'] loop
  execute format('select coalesce(jsonb_agg(payload order by source_position),''[]''::jsonb) from portfleet_v2.%I where owner_id=$1',k) into rows using p_owner;
  result:=jsonb_set(result,array[k],rows,true);
 end loop;
 return result;
end $$;
revoke all on function portfleet_v2.reconstruct_snapshot(uuid,jsonb) from public,anon,authenticated;
create or replace function portfleet_v2.apply_projection_delta(p_owner uuid,p_old_revision bigint,p_old jsonb,p_revision bigint,v_snapshot jsonb)
returns bigint language plpgsql security invoker set search_path='' as $$
declare affected bigint:=0; n bigint; k text;
begin
 -- The source row is already locked by the invoking UPDATE. Lock workspace next.
 perform 1 from portfleet_v2.workspace where owner_id=p_owner and source_revision=p_old_revision for update;
 if not found then raise exception 'DELTA_BASELINE_MISMATCH' using errcode='40001';end if;
 if p_revision<>p_old_revision+1 then raise exception 'DELTA_REVISION_MISMATCH' using errcode='40001';end if;
 if exists(select 1 from portfleet_v2.preflight_snapshot(v_snapshot)) then raise exception 'PROJECTION_VALIDATION_FAILED' using errcode='22023';end if;
 -- Remove only deleted rows, children before parents.
 if p_old->'audit' is distinct from v_snapshot->'audit' then
  delete from portfleet_v2.audit t where t.owner_id=p_owner and not exists(select 1 from jsonb_array_elements(v_snapshot->'audit') r(v) where r.v->>'id'=t.record_id);
  get diagnostics n=row_count; affected:=affected+n;
 end if;
 if p_old->'oils' is distinct from v_snapshot->'oils' then
  delete from portfleet_v2.oils t where t.owner_id=p_owner and not exists(select 1 from jsonb_array_elements(v_snapshot->'oils') r(v) where r.v->>'id'=t.record_id);
  get diagnostics n=row_count; affected:=affected+n;
 end if;
 if p_old->'moves' is distinct from v_snapshot->'moves' then
  delete from portfleet_v2.moves t where t.owner_id=p_owner and not exists(select 1 from jsonb_array_elements(v_snapshot->'moves') r(v) where r.v->>'id'=t.record_id);
  get diagnostics n=row_count; affected:=affected+n;
 end if;
 if p_old->'fuel' is distinct from v_snapshot->'fuel' then
  delete from portfleet_v2.fuel t where t.owner_id=p_owner and not exists(select 1 from jsonb_array_elements(v_snapshot->'fuel') r(v) where r.v->>'id'=t.record_id);
  get diagnostics n=row_count; affected:=affected+n;
 end if;
 if p_old->'cranes' is distinct from v_snapshot->'cranes' then
  delete from portfleet_v2.cranes t where t.owner_id=p_owner and not exists(select 1 from jsonb_array_elements(v_snapshot->'cranes') r(v) where r.v->>'id'=t.record_id);
  get diagnostics n=row_count; affected:=affected+n;
 end if;
 if p_old->'assignments' is distinct from v_snapshot->'assignments' then
  delete from portfleet_v2.assignments t where t.owner_id=p_owner and not exists(select 1 from jsonb_array_elements(v_snapshot->'assignments') r(v) where r.v->>'id'=t.record_id);
  get diagnostics n=row_count; affected:=affected+n;
 end if;
 if p_old->'requests' is distinct from v_snapshot->'requests' then
  delete from portfleet_v2.requests t where t.owner_id=p_owner and not exists(select 1 from jsonb_array_elements(v_snapshot->'requests') r(v) where r.v->>'id'=t.record_id);
  get diagnostics n=row_count; affected:=affected+n;
 end if;
 if p_old->'work' is distinct from v_snapshot->'work' then
  delete from portfleet_v2.work t where t.owner_id=p_owner and not exists(select 1 from jsonb_array_elements(v_snapshot->'work') r(v) where r.v->>'id'=t.record_id);
  get diagnostics n=row_count; affected:=affected+n;
 end if;
 if p_old->'plans' is distinct from v_snapshot->'plans' then
  delete from portfleet_v2.plans t where t.owner_id=p_owner and not exists(select 1 from jsonb_array_elements(v_snapshot->'plans') r(v) where r.v->>'id'=t.record_id);
  get diagnostics n=row_count; affected:=affected+n;
 end if;
 if p_old->'parts' is distinct from v_snapshot->'parts' then
  delete from portfleet_v2.parts t where t.owner_id=p_owner and not exists(select 1 from jsonb_array_elements(v_snapshot->'parts') r(v) where r.v->>'id'=t.record_id);
  get diagnostics n=row_count; affected:=affected+n;
 end if;
 if p_old->'staff' is distinct from v_snapshot->'staff' then
  delete from portfleet_v2.staff t where t.owner_id=p_owner and not exists(select 1 from jsonb_array_elements(v_snapshot->'staff') r(v) where r.v->>'id'=t.record_id);
  get diagnostics n=row_count; affected:=affected+n;
 end if;
 if p_old->'assets' is distinct from v_snapshot->'assets' then
  delete from portfleet_v2.assets t where t.owner_id=p_owner and not exists(select 1 from jsonb_array_elements(v_snapshot->'assets') r(v) where r.v->>'id'=t.record_id);
  get diagnostics n=row_count; affected:=affected+n;
 end if;
 -- Parent-first typed upserts; preserve original ordered JSON payload.
 -- Temporarily move changed ordinal positions outside both old and new ranges
 -- to avoid collisions with the non-deferrable unique position indexes.
 if p_old->'assets' is distinct from v_snapshot->'assets' then
  update portfleet_v2.assets t set source_position=t.source_position+jsonb_array_length(p_old->'assets')+jsonb_array_length(v_snapshot->'assets')+1
  from jsonb_array_elements(v_snapshot->'assets') with ordinality r(value,ord)
  where t.owner_id=p_owner and t.record_id=r.value->>'id' and t.source_position<>r.ord;
  get diagnostics n=row_count; affected:=affected+n;
  insert into portfleet_v2.assets(owner_id,record_id,source_position,payload,code,kind,meter,tank,status,safe)
  select p_owner,r.value->>'id',r.ord,r.value,nullif(r.value->>'code',''),nullif(r.value->>'type',''),nullif(r.value->>'meter','')::numeric,nullif(r.value->>'tank','')::numeric,nullif(r.value->>'status',''),nullif(r.value->>'safe','')
  from jsonb_array_elements(v_snapshot->'assets') with ordinality as r(value,ord)
  where not exists(select 1 from portfleet_v2.assets t where t.owner_id=p_owner and t.record_id=r.value->>'id' and t.source_position=r.ord and t.payload=r.value)
  on conflict(owner_id,record_id) do update set source_position=excluded.source_position,payload=excluded.payload,code=excluded.code,kind=excluded.kind,meter=excluded.meter,tank=excluded.tank,status=excluded.status,safe=excluded.safe;
  get diagnostics n=row_count; affected:=affected+n;
 end if;
 if p_old->'staff' is distinct from v_snapshot->'staff' then
  update portfleet_v2.staff t set source_position=t.source_position+jsonb_array_length(p_old->'staff')+jsonb_array_length(v_snapshot->'staff')+1
  from jsonb_array_elements(v_snapshot->'staff') with ordinality r(value,ord)
  where t.owner_id=p_owner and t.record_id=r.value->>'id' and t.source_position<>r.ord;
  get diagnostics n=row_count; affected:=affected+n;
  insert into portfleet_v2.staff(owner_id,record_id,source_position,payload,code,name,expiry)
  select p_owner,r.value->>'id',r.ord,r.value,nullif(r.value->>'code',''),nullif(r.value->>'name',''),nullif(r.value->>'expiry','')::date
  from jsonb_array_elements(v_snapshot->'staff') with ordinality as r(value,ord)
  where not exists(select 1 from portfleet_v2.staff t where t.owner_id=p_owner and t.record_id=r.value->>'id' and t.source_position=r.ord and t.payload=r.value)
  on conflict(owner_id,record_id) do update set source_position=excluded.source_position,payload=excluded.payload,code=excluded.code,name=excluded.name,expiry=excluded.expiry;
  get diagnostics n=row_count; affected:=affected+n;
 end if;
 if p_old->'parts' is distinct from v_snapshot->'parts' then
  update portfleet_v2.parts t set source_position=t.source_position+jsonb_array_length(p_old->'parts')+jsonb_array_length(v_snapshot->'parts')+1
  from jsonb_array_elements(v_snapshot->'parts') with ordinality r(value,ord)
  where t.owner_id=p_owner and t.record_id=r.value->>'id' and t.source_position<>r.ord;
  get diagnostics n=row_count; affected:=affected+n;
  insert into portfleet_v2.parts(owner_id,record_id,source_position,payload,code,name,qty,min_qty,unit_cost)
  select p_owner,r.value->>'id',r.ord,r.value,nullif(r.value->>'code',''),nullif(r.value->>'name',''),nullif(r.value->>'qty','')::numeric,nullif(r.value->>'min','')::numeric,nullif(r.value->>'cost','')::numeric
  from jsonb_array_elements(v_snapshot->'parts') with ordinality as r(value,ord)
  where not exists(select 1 from portfleet_v2.parts t where t.owner_id=p_owner and t.record_id=r.value->>'id' and t.source_position=r.ord and t.payload=r.value)
  on conflict(owner_id,record_id) do update set source_position=excluded.source_position,payload=excluded.payload,code=excluded.code,name=excluded.name,qty=excluded.qty,min_qty=excluded.min_qty,unit_cost=excluded.unit_cost;
  get diagnostics n=row_count; affected:=affected+n;
 end if;
 if p_old->'plans' is distinct from v_snapshot->'plans' then
  update portfleet_v2.plans t set source_position=t.source_position+jsonb_array_length(p_old->'plans')+jsonb_array_length(v_snapshot->'plans')+1
  from jsonb_array_elements(v_snapshot->'plans') with ordinality r(value,ord)
  where t.owner_id=p_owner and t.record_id=r.value->>'id' and t.source_position<>r.ord;
  get diagnostics n=row_count; affected:=affected+n;
  insert into portfleet_v2.plans(owner_id,record_id,source_position,payload,asset_id,interval_units,last_meter,due_date)
  select p_owner,r.value->>'id',r.ord,r.value,nullif(r.value->>'asset',''),nullif(r.value->>'interval','')::numeric,nullif(r.value->>'last','')::numeric,nullif(r.value->>'due','')::date
  from jsonb_array_elements(v_snapshot->'plans') with ordinality as r(value,ord)
  where not exists(select 1 from portfleet_v2.plans t where t.owner_id=p_owner and t.record_id=r.value->>'id' and t.source_position=r.ord and t.payload=r.value)
  on conflict(owner_id,record_id) do update set source_position=excluded.source_position,payload=excluded.payload,asset_id=excluded.asset_id,interval_units=excluded.interval_units,last_meter=excluded.last_meter,due_date=excluded.due_date;
  get diagnostics n=row_count; affected:=affected+n;
 end if;
 if p_old->'work' is distinct from v_snapshot->'work' then
  update portfleet_v2.work t set source_position=t.source_position+jsonb_array_length(p_old->'work')+jsonb_array_length(v_snapshot->'work')+1
  from jsonb_array_elements(v_snapshot->'work') with ordinality r(value,ord)
  where t.owner_id=p_owner and t.record_id=r.value->>'id' and t.source_position<>r.ord;
  get diagnostics n=row_count; affected:=affected+n;
  insert into portfleet_v2.work(owner_id,record_id,source_position,payload,asset_id,plan_id,work_date,status,cost)
  select p_owner,r.value->>'id',r.ord,r.value,nullif(r.value->>'asset',''),nullif(r.value->>'plan',''),nullif(r.value->>'date','')::date,nullif(r.value->>'status',''),nullif(r.value->>'cost','')::numeric
  from jsonb_array_elements(v_snapshot->'work') with ordinality as r(value,ord)
  where not exists(select 1 from portfleet_v2.work t where t.owner_id=p_owner and t.record_id=r.value->>'id' and t.source_position=r.ord and t.payload=r.value)
  on conflict(owner_id,record_id) do update set source_position=excluded.source_position,payload=excluded.payload,asset_id=excluded.asset_id,plan_id=excluded.plan_id,work_date=excluded.work_date,status=excluded.status,cost=excluded.cost;
  get diagnostics n=row_count; affected:=affected+n;
 end if;
 if p_old->'requests' is distinct from v_snapshot->'requests' then
  update portfleet_v2.requests t set source_position=t.source_position+jsonb_array_length(p_old->'requests')+jsonb_array_length(v_snapshot->'requests')+1
  from jsonb_array_elements(v_snapshot->'requests') with ordinality r(value,ord)
  where t.owner_id=p_owner and t.record_id=r.value->>'id' and t.source_position<>r.ord;
  get diagnostics n=row_count; affected:=affected+n;
  insert into portfleet_v2.requests(owner_id,record_id,source_position,payload,asset_id,driver_id,status,start_at,end_at)
  select p_owner,r.value->>'id',r.ord,r.value,nullif(r.value->>'asset',''),nullif(r.value->>'driver',''),nullif(r.value->>'status',''),nullif(r.value->>'start','')::timestamp,nullif(r.value->>'end','')::timestamp
  from jsonb_array_elements(v_snapshot->'requests') with ordinality as r(value,ord)
  where not exists(select 1 from portfleet_v2.requests t where t.owner_id=p_owner and t.record_id=r.value->>'id' and t.source_position=r.ord and t.payload=r.value)
  on conflict(owner_id,record_id) do update set source_position=excluded.source_position,payload=excluded.payload,asset_id=excluded.asset_id,driver_id=excluded.driver_id,status=excluded.status,start_at=excluded.start_at,end_at=excluded.end_at;
  get diagnostics n=row_count; affected:=affected+n;
 end if;
 if p_old->'assignments' is distinct from v_snapshot->'assignments' then
  update portfleet_v2.assignments t set source_position=t.source_position+jsonb_array_length(p_old->'assignments')+jsonb_array_length(v_snapshot->'assignments')+1
  from jsonb_array_elements(v_snapshot->'assignments') with ordinality r(value,ord)
  where t.owner_id=p_owner and t.record_id=r.value->>'id' and t.source_position<>r.ord;
  get diagnostics n=row_count; affected:=affected+n;
  insert into portfleet_v2.assignments(owner_id,record_id,source_position,payload,asset_id,assigned_on,returned_on,quota)
  select p_owner,r.value->>'id',r.ord,r.value,nullif(r.value->>'asset',''),nullif(r.value->>'date','')::date,nullif(r.value->>'returned','')::date,nullif(r.value->>'quota','')::numeric
  from jsonb_array_elements(v_snapshot->'assignments') with ordinality as r(value,ord)
  where not exists(select 1 from portfleet_v2.assignments t where t.owner_id=p_owner and t.record_id=r.value->>'id' and t.source_position=r.ord and t.payload=r.value)
  on conflict(owner_id,record_id) do update set source_position=excluded.source_position,payload=excluded.payload,asset_id=excluded.asset_id,assigned_on=excluded.assigned_on,returned_on=excluded.returned_on,quota=excluded.quota;
  get diagnostics n=row_count; affected:=affected+n;
 end if;
 if p_old->'cranes' is distinct from v_snapshot->'cranes' then
  update portfleet_v2.cranes t set source_position=t.source_position+jsonb_array_length(p_old->'cranes')+jsonb_array_length(v_snapshot->'cranes')+1
  from jsonb_array_elements(v_snapshot->'cranes') with ordinality r(value,ord)
  where t.owner_id=p_owner and t.record_id=r.value->>'id' and t.source_position<>r.ord;
  get diagnostics n=row_count; affected:=affected+n;
  insert into portfleet_v2.cranes(owner_id,record_id,source_position,payload,asset_id,operator_id,shift_date,shift,work_hours,wait_hours,down_hours,tonnes,fuel_litres)
  select p_owner,r.value->>'id',r.ord,r.value,nullif(r.value->>'asset',''),nullif(r.value->>'operator',''),nullif(r.value->>'date','')::date,nullif(r.value->>'shift',''),nullif(r.value->>'work','')::numeric,nullif(r.value->>'wait','')::numeric,nullif(r.value->>'down','')::numeric,nullif(r.value->>'tons','')::numeric,nullif(r.value->>'fuel','')::numeric
  from jsonb_array_elements(v_snapshot->'cranes') with ordinality as r(value,ord)
  where not exists(select 1 from portfleet_v2.cranes t where t.owner_id=p_owner and t.record_id=r.value->>'id' and t.source_position=r.ord and t.payload=r.value)
  on conflict(owner_id,record_id) do update set source_position=excluded.source_position,payload=excluded.payload,asset_id=excluded.asset_id,operator_id=excluded.operator_id,shift_date=excluded.shift_date,shift=excluded.shift,work_hours=excluded.work_hours,wait_hours=excluded.wait_hours,down_hours=excluded.down_hours,tonnes=excluded.tonnes,fuel_litres=excluded.fuel_litres;
  get diagnostics n=row_count; affected:=affected+n;
 end if;
 if p_old->'fuel' is distinct from v_snapshot->'fuel' then
  update portfleet_v2.fuel t set source_position=t.source_position+jsonb_array_length(p_old->'fuel')+jsonb_array_length(v_snapshot->'fuel')+1
  from jsonb_array_elements(v_snapshot->'fuel') with ordinality r(value,ord)
  where t.owner_id=p_owner and t.record_id=r.value->>'id' and t.source_position<>r.ord;
  get diagnostics n=row_count; affected:=affected+n;
  insert into portfleet_v2.fuel(owner_id,record_id,source_position,payload,asset_id,movement_date,kind,qty,meter)
  select p_owner,r.value->>'id',r.ord,r.value,nullif(r.value->>'asset',''),nullif(r.value->>'date','')::date,nullif(r.value->>'kind',''),nullif(r.value->>'qty','')::numeric,nullif(r.value->>'meter','')::numeric
  from jsonb_array_elements(v_snapshot->'fuel') with ordinality as r(value,ord)
  where not exists(select 1 from portfleet_v2.fuel t where t.owner_id=p_owner and t.record_id=r.value->>'id' and t.source_position=r.ord and t.payload=r.value)
  on conflict(owner_id,record_id) do update set source_position=excluded.source_position,payload=excluded.payload,asset_id=excluded.asset_id,movement_date=excluded.movement_date,kind=excluded.kind,qty=excluded.qty,meter=excluded.meter;
  get diagnostics n=row_count; affected:=affected+n;
 end if;
 if p_old->'moves' is distinct from v_snapshot->'moves' then
  update portfleet_v2.moves t set source_position=t.source_position+jsonb_array_length(p_old->'moves')+jsonb_array_length(v_snapshot->'moves')+1
  from jsonb_array_elements(v_snapshot->'moves') with ordinality r(value,ord)
  where t.owner_id=p_owner and t.record_id=r.value->>'id' and t.source_position<>r.ord;
  get diagnostics n=row_count; affected:=affected+n;
  insert into portfleet_v2.moves(owner_id,record_id,source_position,payload,part_id,work_id,movement_date,kind,qty,unit_cost)
  select p_owner,r.value->>'id',r.ord,r.value,nullif(r.value->>'part',''),nullif(r.value->>'work',''),nullif(r.value->>'date','')::date,nullif(r.value->>'kind',''),nullif(r.value->>'qty','')::numeric,nullif(r.value->>'cost','')::numeric
  from jsonb_array_elements(v_snapshot->'moves') with ordinality as r(value,ord)
  where not exists(select 1 from portfleet_v2.moves t where t.owner_id=p_owner and t.record_id=r.value->>'id' and t.source_position=r.ord and t.payload=r.value)
  on conflict(owner_id,record_id) do update set source_position=excluded.source_position,payload=excluded.payload,part_id=excluded.part_id,work_id=excluded.work_id,movement_date=excluded.movement_date,kind=excluded.kind,qty=excluded.qty,unit_cost=excluded.unit_cost;
  get diagnostics n=row_count; affected:=affected+n;
 end if;
 if p_old->'oils' is distinct from v_snapshot->'oils' then
  update portfleet_v2.oils t set source_position=t.source_position+jsonb_array_length(p_old->'oils')+jsonb_array_length(v_snapshot->'oils')+1
  from jsonb_array_elements(v_snapshot->'oils') with ordinality r(value,ord)
  where t.owner_id=p_owner and t.record_id=r.value->>'id' and t.source_position<>r.ord;
  get diagnostics n=row_count; affected:=affected+n;
  insert into portfleet_v2.oils(owner_id,record_id,source_position,payload,asset_id,oil_type,changed_on,meter,qty,interval_units,cost)
  select p_owner,r.value->>'id',r.ord,r.value,nullif(r.value->>'asset',''),nullif(r.value->>'oil',''),nullif(r.value->>'date','')::date,nullif(r.value->>'meter','')::numeric,nullif(r.value->>'qty','')::numeric,nullif(r.value->>'interval','')::numeric,nullif(r.value->>'cost','')::numeric
  from jsonb_array_elements(v_snapshot->'oils') with ordinality as r(value,ord)
  where not exists(select 1 from portfleet_v2.oils t where t.owner_id=p_owner and t.record_id=r.value->>'id' and t.source_position=r.ord and t.payload=r.value)
  on conflict(owner_id,record_id) do update set source_position=excluded.source_position,payload=excluded.payload,asset_id=excluded.asset_id,oil_type=excluded.oil_type,changed_on=excluded.changed_on,meter=excluded.meter,qty=excluded.qty,interval_units=excluded.interval_units,cost=excluded.cost;
  get diagnostics n=row_count; affected:=affected+n;
 end if;
 if p_old->'audit' is distinct from v_snapshot->'audit' then
  update portfleet_v2.audit t set source_position=t.source_position+jsonb_array_length(p_old->'audit')+jsonb_array_length(v_snapshot->'audit')+1
  from jsonb_array_elements(v_snapshot->'audit') with ordinality r(value,ord)
  where t.owner_id=p_owner and t.record_id=r.value->>'id' and t.source_position<>r.ord;
  get diagnostics n=row_count; affected:=affected+n;
  insert into portfleet_v2.audit(owner_id,record_id,source_position,payload,occurred_at)
  select p_owner,r.value->>'id',r.ord,r.value,nullif(r.value->>'date','')::timestamptz
  from jsonb_array_elements(v_snapshot->'audit') with ordinality as r(value,ord)
  where not exists(select 1 from portfleet_v2.audit t where t.owner_id=p_owner and t.record_id=r.value->>'id' and t.source_position=r.ord and t.payload=r.value)
  on conflict(owner_id,record_id) do update set source_position=excluded.source_position,payload=excluded.payload,occurred_at=excluded.occurred_at;
  get diagnostics n=row_count; affected:=affected+n;
 end if;
 -- Preserve the historical fuel-stock invariant and complete equality check.
 if exists(select 1 from (select sum(sum(case when kind='استلام' then qty else -qty end)) over(order by movement_date) balance
 from portfleet_v2.fuel where owner_id=p_owner group by movement_date) q where balance < -0.00000001) then
  raise exception 'PROJECTION_VALIDATION_FAILED' using errcode='22023';
 end if;
 update portfleet_v2.workspace set source_revision=p_revision,staged_at=now() where owner_id=p_owner;
 if portfleet_v2.reconstruct_snapshot(p_owner,v_snapshot) is distinct from v_snapshot then
  raise exception 'DELTA_RECONCILIATION_FAILED' using errcode='40001';
 end if;
 update portfleet_v2.projection_status set source_revision=p_revision,projected_revision=p_revision,state='ready',error_state=null,checked_at=clock_timestamp(),refresh_mode='delta',delta_rows=affected where owner_id=p_owner;
 if not found then raise exception 'PROJECTION_STATUS_MISSING';end if;
 return affected;
end $$;
revoke all on function portfleet_v2.apply_projection_delta(uuid,bigint,jsonb,bigint,jsonb) from public,anon,authenticated;

-- Full candidate rebuild for legitimate key swaps and FK rearrangements.
create function portfleet_v2.rebuild_primary_candidate(p_owner uuid,p_expected bigint,v_snapshot jsonb)
returns void language plpgsql security invoker set search_path='' as $$
begin
 perform 1 from portfleet_v2.workspace where owner_id=p_owner and source_revision=p_expected for update;
 if not found then raise exception 'PRIMARY_BASELINE_MISMATCH' using errcode='40001';end if;
 if exists(select 1 from portfleet_v2.preflight_snapshot(v_snapshot)) then raise exception 'PROJECTION_VALIDATION_FAILED' using errcode='22023';end if;
 delete from portfleet_v2.audit where owner_id=p_owner;
 delete from portfleet_v2.oils where owner_id=p_owner;
 delete from portfleet_v2.moves where owner_id=p_owner;
 delete from portfleet_v2.fuel where owner_id=p_owner;
 delete from portfleet_v2.cranes where owner_id=p_owner;
 delete from portfleet_v2.assignments where owner_id=p_owner;
 delete from portfleet_v2.requests where owner_id=p_owner;
 delete from portfleet_v2.work where owner_id=p_owner;
 delete from portfleet_v2.plans where owner_id=p_owner;
 delete from portfleet_v2.parts where owner_id=p_owner;
 delete from portfleet_v2.staff where owner_id=p_owner;
 delete from portfleet_v2.assets where owner_id=p_owner;
 insert into portfleet_v2.assets(owner_id,record_id,source_position,payload,code,kind,meter,tank,status,safe)
  select p_owner,r.value->>'id',r.ord,r.value,nullif(r.value->>'code',''),nullif(r.value->>'type',''),nullif(r.value->>'meter','')::numeric,nullif(r.value->>'tank','')::numeric,nullif(r.value->>'status',''),nullif(r.value->>'safe','')
  from jsonb_array_elements(v_snapshot->'assets') with ordinality as r(value,ord);
 insert into portfleet_v2.staff(owner_id,record_id,source_position,payload,code,name,expiry)
  select p_owner,r.value->>'id',r.ord,r.value,nullif(r.value->>'code',''),nullif(r.value->>'name',''),nullif(r.value->>'expiry','')::date
  from jsonb_array_elements(v_snapshot->'staff') with ordinality as r(value,ord);
 insert into portfleet_v2.parts(owner_id,record_id,source_position,payload,code,name,qty,min_qty,unit_cost)
  select p_owner,r.value->>'id',r.ord,r.value,nullif(r.value->>'code',''),nullif(r.value->>'name',''),nullif(r.value->>'qty','')::numeric,nullif(r.value->>'min','')::numeric,nullif(r.value->>'cost','')::numeric
  from jsonb_array_elements(v_snapshot->'parts') with ordinality as r(value,ord);
 insert into portfleet_v2.plans(owner_id,record_id,source_position,payload,asset_id,interval_units,last_meter,due_date)
  select p_owner,r.value->>'id',r.ord,r.value,nullif(r.value->>'asset',''),nullif(r.value->>'interval','')::numeric,nullif(r.value->>'last','')::numeric,nullif(r.value->>'due','')::date
  from jsonb_array_elements(v_snapshot->'plans') with ordinality as r(value,ord);
 insert into portfleet_v2.work(owner_id,record_id,source_position,payload,asset_id,plan_id,work_date,status,cost)
  select p_owner,r.value->>'id',r.ord,r.value,nullif(r.value->>'asset',''),nullif(r.value->>'plan',''),nullif(r.value->>'date','')::date,nullif(r.value->>'status',''),nullif(r.value->>'cost','')::numeric
  from jsonb_array_elements(v_snapshot->'work') with ordinality as r(value,ord);
 insert into portfleet_v2.requests(owner_id,record_id,source_position,payload,asset_id,driver_id,status,start_at,end_at)
  select p_owner,r.value->>'id',r.ord,r.value,nullif(r.value->>'asset',''),nullif(r.value->>'driver',''),nullif(r.value->>'status',''),nullif(r.value->>'start','')::timestamp,nullif(r.value->>'end','')::timestamp
  from jsonb_array_elements(v_snapshot->'requests') with ordinality as r(value,ord);
 insert into portfleet_v2.assignments(owner_id,record_id,source_position,payload,asset_id,assigned_on,returned_on,quota)
  select p_owner,r.value->>'id',r.ord,r.value,nullif(r.value->>'asset',''),nullif(r.value->>'date','')::date,nullif(r.value->>'returned','')::date,nullif(r.value->>'quota','')::numeric
  from jsonb_array_elements(v_snapshot->'assignments') with ordinality as r(value,ord);
 insert into portfleet_v2.cranes(owner_id,record_id,source_position,payload,asset_id,operator_id,shift_date,shift,work_hours,wait_hours,down_hours,tonnes,fuel_litres)
  select p_owner,r.value->>'id',r.ord,r.value,nullif(r.value->>'asset',''),nullif(r.value->>'operator',''),nullif(r.value->>'date','')::date,nullif(r.value->>'shift',''),nullif(r.value->>'work','')::numeric,nullif(r.value->>'wait','')::numeric,nullif(r.value->>'down','')::numeric,nullif(r.value->>'tons','')::numeric,nullif(r.value->>'fuel','')::numeric
  from jsonb_array_elements(v_snapshot->'cranes') with ordinality as r(value,ord);
 insert into portfleet_v2.fuel(owner_id,record_id,source_position,payload,asset_id,movement_date,kind,qty,meter)
  select p_owner,r.value->>'id',r.ord,r.value,nullif(r.value->>'asset',''),nullif(r.value->>'date','')::date,nullif(r.value->>'kind',''),nullif(r.value->>'qty','')::numeric,nullif(r.value->>'meter','')::numeric
  from jsonb_array_elements(v_snapshot->'fuel') with ordinality as r(value,ord);
 insert into portfleet_v2.moves(owner_id,record_id,source_position,payload,part_id,work_id,movement_date,kind,qty,unit_cost)
  select p_owner,r.value->>'id',r.ord,r.value,nullif(r.value->>'part',''),nullif(r.value->>'work',''),nullif(r.value->>'date','')::date,nullif(r.value->>'kind',''),nullif(r.value->>'qty','')::numeric,nullif(r.value->>'cost','')::numeric
  from jsonb_array_elements(v_snapshot->'moves') with ordinality as r(value,ord);
 insert into portfleet_v2.oils(owner_id,record_id,source_position,payload,asset_id,oil_type,changed_on,meter,qty,interval_units,cost)
  select p_owner,r.value->>'id',r.ord,r.value,nullif(r.value->>'asset',''),nullif(r.value->>'oil',''),nullif(r.value->>'date','')::date,nullif(r.value->>'meter','')::numeric,nullif(r.value->>'qty','')::numeric,nullif(r.value->>'interval','')::numeric,nullif(r.value->>'cost','')::numeric
  from jsonb_array_elements(v_snapshot->'oils') with ordinality as r(value,ord);
 insert into portfleet_v2.audit(owner_id,record_id,source_position,payload,occurred_at)
  select p_owner,r.value->>'id',r.ord,r.value,nullif(r.value->>'date','')::timestamptz
  from jsonb_array_elements(v_snapshot->'audit') with ordinality as r(value,ord);
 if exists(select 1 from (select sum(sum(case when kind='استلام' then qty else -qty end)) over(order by movement_date) balance from portfleet_v2.fuel where owner_id=p_owner group by movement_date) q where balance < -0.00000001) then raise exception 'PROJECTION_VALIDATION_FAILED' using errcode='22023';end if;
 if portfleet_v2.reconstruct_snapshot(p_owner,v_snapshot) is distinct from v_snapshot then raise exception 'PRIMARY_RECONCILIATION_FAILED' using errcode='40001';end if;
 update portfleet_v2.workspace set source_revision=p_expected+1,staged_at=now() where owner_id=p_owner;
 update portfleet_v2.projection_status set source_revision=p_expected+1,projected_revision=p_expected+1,state='ready',error_state=null,checked_at=clock_timestamp(),refresh_mode='fallback',delta_rows=null where owner_id=p_owner;
end $$;
revoke all on function portfleet_v2.rebuild_primary_candidate(uuid,bigint,jsonb) from public,anon,authenticated;
create function portfleet_v2.prepare_primary_write(p_owner uuid,p_expected bigint,p_old jsonb,p_new jsonb)
returns void language plpgsql security invoker set search_path='' as $$
begin
 -- The legacy mirror row is locked by the calling owner RPC.
 if portfleet_v2.write_authority(p_owner)<>'v2' then raise exception 'V2_MODE_REQUIRED' using errcode='55000';end if;
 if portfleet_v2.reconstruct_snapshot(p_owner,p_old) is distinct from p_old then raise exception 'PRIMARY_RECONCILIATION_FAILED' using errcode='40001';end if;
 begin
  perform portfleet_v2.apply_projection_delta(p_owner,p_expected,p_old,p_expected+1,p_new);
 exception when unique_violation or foreign_key_violation then
  begin
   perform portfleet_v2.rebuild_primary_candidate(p_owner,p_expected,p_new);
  exception when integrity_constraint_violation or data_exception then raise exception 'PROJECTION_VALIDATION_FAILED' using errcode='22023';end;
 when check_violation or not_null_violation or invalid_datetime_format or datetime_field_overflow or numeric_value_out_of_range or invalid_text_representation then
  raise exception 'PROJECTION_VALIDATION_FAILED' using errcode='22023';
 end;
end $$;
revoke all on function portfleet_v2.prepare_primary_write(uuid,bigint,jsonb,jsonb) from public,anon,authenticated;
create or replace function portfleet_v2.source_projection_after_write()
returns trigger language plpgsql security invoker set search_path='' as $$
declare mode text:='full';
begin
 if portfleet_v2.write_authority(new.owner_id)='v2' then
  -- A V1 write is legal only as the mirror of an already prepared V2 revision.
  if tg_op<>'UPDATE' or not exists(select 1 from portfleet_v2.workspace w join portfleet_v2.projection_status p on p.owner_id=w.owner_id
  where w.owner_id=new.owner_id and w.source_revision=new.revision and p.state='ready' and p.projected_revision=new.revision and p.source_revision=new.revision)
  or portfleet_v2.reconstruct_snapshot(new.owner_id,new.snapshot) is distinct from new.snapshot then
   raise exception 'V2_PRIMARY_WRITE_REQUIRED' using errcode='55000';
  end if;
  return new;
 end if;
 if tg_op='UPDATE' and exists(select 1 from portfleet_v2.projection_status p where p.owner_id=new.owner_id and p.state='ready' and p.source_revision=old.revision and p.projected_revision=old.revision) then
  begin
   perform portfleet_v2.apply_projection_delta(new.owner_id,old.revision,old.snapshot,new.revision,new.snapshot);
   return new;
  exception when unique_violation or foreign_key_violation then
   -- Nested transaction rolls back all partial delta writes before full rebuild.
   mode:='fallback';
  when check_violation or not_null_violation or invalid_datetime_format or datetime_field_overflow or numeric_value_out_of_range or invalid_text_representation then
   raise exception 'PROJECTION_VALIDATION_FAILED' using errcode='22023';
  end;
 end if;
 if portfleet_v2.refresh_projection(new.owner_id) is distinct from 'ready' then
  raise exception 'PROJECTION_VALIDATION_FAILED' using errcode='22023';
 end if;
 update portfleet_v2.projection_status set refresh_mode=mode,delta_rows=null where owner_id=new.owner_id;
 return new;
end $$;
revoke all on function portfleet_v2.source_projection_after_write() from public,anon,authenticated;

create or replace function public.portfleet_save(p_expected bigint,p_snapshot jsonb)
returns bigint language plpgsql security definer set search_path='' as $$
declare v_owner uuid:=auth.uid(); v_revision bigint; v_current jsonb; v_result bigint; primary_mode text;
begin
 if v_owner is null or not exists(select 1 from public.portfleet_owner o where o.user_id=v_owner) then
  raise exception 'OWNER_REQUIRED' using errcode='42501';
 end if;
 if p_expected is null or p_expected<0 then
  raise exception 'INVALID_SNAPSHOT' using errcode='22023';
 end if;
 perform portfleet_guard.validate_snapshot(p_snapshot);
 select revision,snapshot into v_revision,v_current from public.portfleet_state where owner_id=v_owner for update;
 if not found then
  if p_expected<>0 then raise exception 'REVISION_CONFLICT' using errcode='40001';end if;
  insert into public.portfleet_state(owner_id,revision,snapshot) values(v_owner,1,p_snapshot)
  on conflict(owner_id) do nothing returning revision into v_result;
  if v_result is not null then return v_result;end if;
  -- Another writer initialized the row first: inspect its committed revision.
  select revision,snapshot into v_revision,v_current from public.portfleet_state where owner_id=v_owner for update;
 end if;
 primary_mode:=portfleet_v2.write_authority(v_owner);
 if primary_mode='v2' then
  -- Lock order is legacy state then workspace. The snapshot returned from V2
  -- is the baseline; the V1 copy must match before we change anything.
  select r.revision,r.snapshot into strict v_revision,v_current from portfleet_v2.read_compat_snapshot(v_owner) r;
 end if;
 if v_revision-1=p_expected and v_current=p_snapshot then
  if not exists(select 1 from portfleet_v2.projection_status p where p.owner_id=v_owner and p.state='ready' and p.source_revision=v_revision and p.projected_revision=v_revision) then
   raise exception 'PROJECTION_NOT_READY' using errcode='40001';
  end if;
  return v_revision;
 end if;
 if v_revision is distinct from p_expected then raise exception 'REVISION_CONFLICT' using errcode='40001';end if;
 if primary_mode='v2' then
  perform portfleet_v2.prepare_primary_write(v_owner,v_revision,v_current,p_snapshot);
 end if;
 update public.portfleet_state set revision=revision+1,snapshot=p_snapshot,updated_at=now()
 where owner_id=v_owner and revision=p_expected returning revision into v_result;
 if v_result is null then raise exception 'REVISION_CONFLICT' using errcode='40001';end if;
 return v_result;
end $$;
revoke all on function public.portfleet_save(bigint,jsonb) from public,anon,authenticated;
grant execute on function public.portfleet_save(bigint,jsonb) to authenticated;
notify pgrst,'reload schema';

-- DBA-only transition and rollback: the latest committed V2 revision is
-- already mirrored in V1. Never restore an older revision or discard writes.
create function portfleet_v2.set_write_authority(p_owner uuid,p_expected bigint,p_target text)
returns text language plpgsql security invoker set search_path='' as $$
declare r bigint; s jsonb; prior text;
begin
 if p_target is null or p_target not in ('v1','v2') then raise exception 'INVALID_AUTHORITY' using errcode='22023';end if;
 select revision,snapshot into r,s from public.portfleet_state where owner_id=p_owner for update;
 if r is null or p_expected is distinct from r then raise exception 'REVISION_CONFLICT' using errcode='40001';end if;
 prior:=portfleet_v2.write_authority(p_owner);
 if not exists(select 1 from portfleet_v2.read_compat_snapshot(p_owner) x where x.revision=r and x.snapshot=s) then raise exception 'AUTHORITY_RECONCILIATION_FAILED' using errcode='40001';end if;
 if prior=p_target then return prior;end if;
 if p_target='v2' and (exists(select 1 from public.portfleet_staff_access where enabled) or exists(select 1 from portfleet_v2.api_workspace where owner_id=p_owner)) then
  raise exception 'STAFF_OR_INDEPENDENT_WRITERS_NOT_MIGRATED' using errcode='55000';
 end if;
 insert into public.portfleet_secure_archive(owner_id,revision,snapshot,changed_by) values(p_owner,r,s,auth.uid()) on conflict(owner_id,revision) do nothing;
 if not exists(select 1 from public.portfleet_secure_archive a where a.owner_id=p_owner and a.revision=r and a.snapshot=s) then raise exception 'AUTHORITY_CHECKPOINT_FAILED';end if;
 insert into portfleet_v2.authority_control(owner_id,mode) values(p_owner,p_target)
 on conflict(owner_id) do update set mode=excluded.mode,switched_at=clock_timestamp();
 insert into portfleet_v2.authority_history(owner_id,previous_mode,new_mode,revision,snapshot_digest) values(p_owner,prior,p_target,r,md5(s::text));
 return p_target;
end $$;
revoke all on function portfleet_v2.set_write_authority(uuid,bigint,text) from public,anon,authenticated;
commit;

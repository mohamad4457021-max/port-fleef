-- Incremental relational projection. V1 remains authoritative; the full
-- projection is the safe fallback for rare FK/unique-key rearrangements.
-- All writes and reconciliation are within the original save transaction.
begin;
set local lock_timeout='5s';
lock table public.portfleet_state in share row exclusive mode;
alter table portfleet_v2.projection_status add column refresh_mode text not null default 'full' check(refresh_mode in ('full','delta','fallback'));
alter table portfleet_v2.projection_status add column delta_rows bigint check(delta_rows>=0);
create function portfleet_v2.apply_projection_delta(p_owner uuid,p_old_revision bigint,p_old jsonb,p_revision bigint,v_snapshot jsonb)
returns bigint language plpgsql security invoker set search_path='' as $$
declare affected bigint:=0; n bigint; k text;
begin
 -- The source row is already locked by the invoking UPDATE. Lock workspace next.
 perform 1 from portfleet_v2.workspace where owner_id=p_owner and source_revision=p_old_revision for update;
 if not found then raise exception 'DELTA_BASELINE_MISMATCH' using errcode='40001';end if;
 if p_revision<>p_old_revision+1 then raise exception 'DELTA_REVISION_MISMATCH' using errcode='40001';end if;
 if exists(select 1 from portfleet_v2.preflight(p_owner)) then raise exception 'PROJECTION_VALIDATION_FAILED' using errcode='22023';end if;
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
 if (select count(*) from portfleet_v2.verify_owner(p_owner) where exact_match)<>12 then
  raise exception 'DELTA_RECONCILIATION_FAILED' using errcode='40001';
 end if;
 update portfleet_v2.projection_status set source_revision=p_revision,projected_revision=p_revision,state='ready',error_state=null,checked_at=clock_timestamp(),refresh_mode='delta',delta_rows=affected where owner_id=p_owner;
 if not found then raise exception 'PROJECTION_STATUS_MISSING';end if;
 return affected;
end $$;
revoke all on function portfleet_v2.apply_projection_delta(uuid,bigint,jsonb,bigint,jsonb) from public,anon,authenticated;
create or replace function portfleet_v2.source_projection_after_write()
returns trigger language plpgsql security invoker set search_path='' as $$
declare mode text:='full';
begin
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
commit;

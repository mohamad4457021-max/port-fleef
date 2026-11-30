-- STAGED. Run after native engine, native reads/reports and staff scripts.
-- Native activation is private; cannot be invoked through a client API.
create table portfleet_v2.native_checkpoint(
 owner_id uuid primary key references portfleet_v2.native_workspace(owner_id),
 revision bigint not null, snapshot_sha256 text not null check(length(snapshot_sha256)=64),
 counts jsonb not null, activated_at timestamptz not null default clock_timestamp()
);
alter table portfleet_v2.native_checkpoint enable row level security;
revoke all on portfleet_v2.native_checkpoint from public,anon,authenticated;
create trigger native_checkpoint_immutable before update or delete or truncate on portfleet_v2.native_checkpoint for each statement execute function portfleet_v2.reject_audit_mutation();

create function portfleet_v2.native_activate(p_owner uuid,p_expected bigint,p_digest text)
returns bigint language plpgsql set search_path to '' as $f$
declare r bigint;s jsonb;d text;c jsonb;meta jsonb;
begin
 -- The operator must independently verify backups and retire old clients before calling.
 select revision,snapshot into r,s from public.portfleet_state where owner_id=p_owner for update;
 if not found or r is distinct from p_expected then raise exception 'REVISION_CONFLICT' using errcode='40001';end if;
 if exists(select 1 from portfleet_v2.native_workspace where owner_id=p_owner) then raise exception 'ALREADY_MIGRATED' using errcode='55000';end if;
 if not exists(select 1 from public.portfleet_owner where user_id=p_owner) then raise exception 'OWNER_REQUIRED' using errcode='42501';end if;
 d:=encode(sha256(convert_to(s::text,'UTF8')),'hex');
 if d is distinct from p_digest then raise exception 'CHECKPOINT_DIGEST_MISMATCH' using errcode='22023';end if;
 perform 1 from portfleet_v2.workspace where owner_id=p_owner and source_revision=r for update;
 if not found then raise exception 'WORKSPACE_NOT_READY' using errcode='55000';end if;
 if not exists(select 1 from portfleet_v2.read_compat_snapshot(p_owner) t where t.revision=r and t.snapshot=s)
 or (select count(*) from portfleet_v2.verify_owner(p_owner) v where v.exact_match and v.source_count=v.staged_count)<>12
 or exists(select 1 from portfleet_v2.preflight_snapshot(s)) then raise exception 'MIGRATION_PARITY_FAILED' using errcode='55000';end if;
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
 then raise exception 'UNMIGRATED_INDEPENDENT_DATA' using errcode='55000';end if;
 insert into public.portfleet_secure_archive(owner_id,revision,snapshot,changed_by) values(p_owner,r,s,null) on conflict(owner_id,revision) do nothing;
 if not exists(select 1 from public.portfleet_secure_archive a where a.owner_id=p_owner and a.revision=r and a.snapshot=s) then raise exception 'CHECKPOINT_ARCHIVE_MISMATCH' using errcode='55000';end if;
 select jsonb_object_agg(v.section,v.source_count) into c from portfleet_v2.verify_owner(p_owner) v;
 meta:=s-array['assets','staff','parts','plans','work','requests','assignments','cranes','fuel','moves','oils','audit'];
 insert into portfleet_v2.native_workspace(owner_id,revision,checkpoint_revision,enabled,metadata) values(p_owner,r,r,true,meta);
 insert into portfleet_v2.native_checkpoint(owner_id,revision,snapshot_sha256,counts) values(p_owner,r,d,c);
 return r;
end $f$;
revoke all on function portfleet_v2.native_activate(uuid,bigint,text) from public,anon,authenticated;

-- Only committed native mutations appear in this append-only, revision-pinned feed.
create table portfleet_v2.native_change(
 owner_id uuid not null references portfleet_v2.native_workspace(owner_id),
 revision bigint not null, seq bigint generated always as identity,
 section text not null check(section in ('assets','staff','parts','plans','work','requests','assignments','cranes','fuel','moves','oils','audit')),
 record_id text not null, position bigint not null, deleted boolean not null, payload jsonb,
 primary key(owner_id,revision,seq),
 check((deleted and payload is null) or (not deleted and jsonb_typeof(payload)='object' and payload->>'id'=record_id))
);
alter table portfleet_v2.native_change enable row level security;
revoke all on portfleet_v2.native_change from public,anon,authenticated;
create trigger native_change_immutable before update or delete or truncate on portfleet_v2.native_change for each statement execute function portfleet_v2.reject_audit_mutation();
create function portfleet_v2.capture_native_change() returns trigger language plpgsql set search_path to '' as $f$
declare u uuid; r bigint;
begin
 u:=case when tg_op='DELETE' then old.owner_id else new.owner_id end;
 select revision into r from portfleet_v2.native_workspace where owner_id=u and enabled for update;
 if found then
  if tg_op='UPDATE' and (old.owner_id<>new.owner_id or old.record_id<>new.record_id) then raise exception 'IMMUTABLE_RECORD_ID' using errcode='22023';end if;
  if tg_op='DELETE' then insert into portfleet_v2.native_change(owner_id,revision,section,record_id,position,deleted,payload) values(u,r+1,tg_table_name,old.record_id,old.source_position,true,null);
  elsif tg_op='INSERT' or old.payload is distinct from new.payload or old.source_position<>new.source_position then
   insert into portfleet_v2.native_change(owner_id,revision,section,record_id,position,deleted,payload) values(u,r+1,tg_table_name,new.record_id,new.source_position,false,new.payload);
  end if;
 end if;
 if tg_op='DELETE' then return old;end if;return new;
end $f$;
revoke all on function portfleet_v2.capture_native_change() from public,anon,authenticated;
do $triggers$ declare k text;begin
 foreach k in array array['assets','staff','parts','plans','work','requests','assignments','cranes','fuel','moves','oils','audit'] loop
 execute format('create trigger native_capture_change after insert or update or delete on portfleet_v2.%I for each row execute function portfleet_v2.capture_native_change()',k);
 end loop;
end $triggers$;
-- Every feed page is tied to a single head revision. No older partial page is
-- silently merged when another writer commits during a pull.
create function portfleet_v2.native_changes(u uuid,p_since bigint,p_head bigint,p_after bigint,p_limit int) returns jsonb
language plpgsql set search_path to '' as $f$
declare r bigint;c bigint;rows jsonb;n bigint;
begin
 if p_since is null or p_head is null or p_after is null or p_limit is null or p_since<1 or p_head<p_since or p_after<0 or p_limit not between 1 and 250 then raise exception 'INVALID_CURSOR' using errcode='22023';end if;
 r:=portfleet_v2.native_revision(u);
 if r<>p_head then raise exception 'REVISION_CONFLICT' using errcode='40001';end if;
 select checkpoint_revision into c from portfleet_v2.native_workspace where owner_id=u;
 if p_since<c then raise exception 'REBASE_REQUIRED' using errcode='55000';end if;
 select coalesce(jsonb_agg(to_jsonb(t) order by t.seq),'[]'),max(t.seq) into rows,n from (
 select revision,seq,section,record_id,position,deleted,payload from portfleet_v2.native_change
 where owner_id=u and revision>p_since and revision<=p_head and seq>p_after order by seq limit p_limit
 ) t;
 return jsonb_build_object('revision',r,'rows',rows,'next_after',n);
end $f$;
create function public.portfleet_native_changes(p_since bigint,p_head bigint,p_after bigint,p_limit int) returns jsonb
language plpgsql security definer set search_path to '' as $f$
begin
 if not portfleet_guard.owner_active() then raise exception 'OWNER_REQUIRED' using errcode='42501';end if;
 return portfleet_v2.native_changes(auth.uid(),p_since,p_head,p_after,p_limit);
end $f$;
revoke all on function portfleet_v2.native_changes(uuid,bigint,bigint,bigint,int),public.portfleet_native_changes(bigint,bigint,bigint,int) from public,anon,authenticated;
-- Legacy administrative projection routines must refuse to rebuild the now-authoritative tables.

CREATE OR REPLACE FUNCTION portfleet_v2.apply_projection_delta(p_owner uuid, p_old_revision bigint, p_old jsonb, p_revision bigint, v_snapshot jsonb)
 RETURNS bigint
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare affected bigint:=0; n bigint; k text;
begin
 if exists(select 1 from portfleet_v2.native_workspace where owner_id=p_owner and enabled) then raise exception 'NATIVE_AUTHORITY_REQUIRED' using errcode='55000';end if;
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
end $function$;

CREATE OR REPLACE FUNCTION portfleet_v2.prepare_primary_write(p_owner uuid, p_expected bigint, p_old jsonb, p_new jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
begin
 if exists(select 1 from portfleet_v2.native_workspace where owner_id=p_owner and enabled) then raise exception 'NATIVE_AUTHORITY_REQUIRED' using errcode='55000';end if;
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
end $function$;

CREATE OR REPLACE FUNCTION portfleet_v2.rebuild_primary_candidate(p_owner uuid, p_expected bigint, v_snapshot jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
begin
 if exists(select 1 from portfleet_v2.native_workspace where owner_id=p_owner and enabled) then raise exception 'NATIVE_AUTHORITY_REQUIRED' using errcode='55000';end if;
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
end $function$;

CREATE OR REPLACE FUNCTION portfleet_v2.refresh_projection(p_owner uuid)
 RETURNS text
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare r bigint; old_r bigint; failure text; new_state text;
begin
 if exists(select 1 from portfleet_v2.native_workspace where owner_id=p_owner and enabled) then raise exception 'NATIVE_AUTHORITY_REQUIRED' using errcode='55000';end if;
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
end $function$;

CREATE OR REPLACE FUNCTION portfleet_v2.set_write_authority(p_owner uuid, p_expected bigint, p_target text)
 RETURNS text
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare r bigint; s jsonb; prior text;
begin
 if exists(select 1 from portfleet_v2.native_workspace where owner_id=p_owner and enabled) then raise exception 'NATIVE_AUTHORITY_REQUIRED' using errcode='55000';end if;
 if p_target is null or p_target not in ('v1','v2') then raise exception 'INVALID_AUTHORITY' using errcode='22023';end if;
 select revision,snapshot into r,s from public.portfleet_state where owner_id=p_owner for update;
 if r is null or p_expected is distinct from r then raise exception 'REVISION_CONFLICT' using errcode='40001';end if;
 prior:=portfleet_v2.write_authority(p_owner);
 if not exists(select 1 from portfleet_v2.read_compat_snapshot(p_owner) x where x.revision=r and x.snapshot=s) then raise exception 'AUTHORITY_RECONCILIATION_FAILED' using errcode='40001';end if;
 if prior=p_target then return prior;end if;
 if p_target='v2' and exists(select 1 from portfleet_v2.api_workspace where owner_id=p_owner) then
  raise exception 'INDEPENDENT_WRITERS_NOT_MIGRATED' using errcode='55000';
 end if;
 insert into public.portfleet_secure_archive(owner_id,revision,snapshot,changed_by) values(p_owner,r,s,auth.uid()) on conflict(owner_id,revision) do nothing;
 if not exists(select 1 from public.portfleet_secure_archive a where a.owner_id=p_owner and a.revision=r and a.snapshot=s) then raise exception 'AUTHORITY_CHECKPOINT_FAILED';end if;
 insert into portfleet_v2.authority_control(owner_id,mode) values(p_owner,p_target)
 on conflict(owner_id) do update set mode=excluded.mode,switched_at=clock_timestamp();
 insert into portfleet_v2.authority_history(owner_id,previous_mode,new_mode,revision,snapshot_digest) values(p_owner,prior,p_target,r,md5(s::text));
 return p_target;
end $function$;

CREATE OR REPLACE FUNCTION portfleet_v2.stage_owner(p_owner uuid, p_expected bigint)
 RETURNS bigint
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare v_snapshot jsonb; v_revision bigint; k text;
begin
 if exists(select 1 from portfleet_v2.native_workspace where owner_id=p_owner and enabled) then raise exception 'NATIVE_AUTHORITY_REQUIRED' using errcode='55000';end if;
 select revision,snapshot into v_revision,v_snapshot
 from public.portfleet_state where owner_id=p_owner for share;
 if p_expected is null or v_revision is null or p_expected<>v_revision then
   raise exception 'SOURCE_REVISION_CHANGED' using errcode='40001';
 end if;
 if jsonb_typeof(v_snapshot) is distinct from 'object' or v_snapshot->'version' is distinct from '1'::jsonb then
   raise exception 'INVALID_SNAPSHOT';
 end if;
 foreach k in array array['assets','staff','parts','plans','work','requests','assignments','cranes','fuel','moves','oils','audit'] loop
   if jsonb_typeof(v_snapshot->k) is distinct from 'array' then raise exception 'INVALID_SECTION: %',k; end if;
   if exists(select 1 from jsonb_array_elements(v_snapshot->k) r(value)
      where jsonb_typeof(r.value) is distinct from 'object'
         or jsonb_typeof(r.value->'id') is distinct from 'string'
         or btrim(r.value->>'id')='') then raise exception 'INVALID_RECORD: %',k; end if;
 end loop;
 if exists(select 1 from portfleet_v2.workspace where owner_id=p_owner) then
   raise exception 'ALREADY_STAGED';
 end if;
 insert into portfleet_v2.workspace(owner_id,source_revision) values(p_owner,v_revision);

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

 -- Historical fuel stock check by day, matching the current app's day-level policy.
 if exists(
   select 1 from (
     select sum(sum(case when kind='استلام' then qty else -qty end)) over(order by movement_date) as balance
     from portfleet_v2.fuel where owner_id=p_owner group by movement_date
   ) q where balance < -0.00000001
 ) then raise exception 'NEGATIVE_HISTORICAL_FUEL_BALANCE'; end if;
 if exists(select 1 from portfleet_v2.verify_owner(p_owner) where exact_match is distinct from true) then
   raise exception 'RECONCILIATION_FAILED';
 end if;
 return v_revision;
end; $function$;

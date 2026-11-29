-- 017: staged service vehicle dispatch and return; owner only.
-- Immutable trip events; no changes to imported V1 records or live asset state.
begin;
alter table portfleet_v2.server_audit drop constraint server_audit_action_check;
alter table portfleet_v2.server_audit add constraint server_audit_action_check check(action in
 ('fuel.post','inventory.post','access.set','maintenance.advance','request.decide','crane.register','trip.move'));
create table portfleet_v2.trip_event (
 owner_id uuid not null references portfleet_v2.api_workspace(owner_id),
 operation_id uuid not null, sequence_no bigint not null check(sequence_no>0),
 request_id text not null,asset_id text not null,driver_id text not null,
 kind text not null check(kind in ('dispatch','return')),
 meter numeric not null check(meter>=0 and meter::text not in ('NaN','Infinity','-Infinity')),
 actor_id uuid not null,occurred_at timestamptz not null default clock_timestamp(),
 primary key(owner_id,operation_id),unique(owner_id,sequence_no),unique(owner_id,request_id,kind),
 foreign key(owner_id,request_id) references portfleet_v2.requests(owner_id,record_id),
 foreign key(owner_id,asset_id) references portfleet_v2.assets(owner_id,record_id),
 foreign key(owner_id,driver_id) references portfleet_v2.staff(owner_id,record_id)
);
alter table portfleet_v2.trip_event enable row level security;
revoke all on portfleet_v2.trip_event from public,anon,authenticated;
create index trip_asset_meter_idx on portfleet_v2.trip_event(owner_id,asset_id,meter desc);
create trigger trip_append_only before update or delete or truncate on portfleet_v2.trip_event
 for each statement execute function portfleet_v2.reject_audit_mutation();

-- Project trip status over the original reservation decision, preserving asset/driver.
create or replace function portfleet_v2.effective_requests(p_owner uuid)
returns table(request_id text,status text,asset_id text,driver_id text,start_at timestamp,end_at timestamp)
language sql stable security invoker set search_path='' as $$
 select r.record_id,
 case t.kind when 'dispatch' then 'منطلق' when 'return' then 'مغلق' else coalesce(d.next_status,r.status) end,
 case when t.operation_id is not null then t.asset_id when d.operation_id is null then r.asset_id else d.asset_id end,
 case when t.operation_id is not null then t.driver_id when d.operation_id is null then r.driver_id else d.driver_id end,
 r.start_at,r.end_at
 from portfleet_v2.requests r left join lateral (
  select x.operation_id,x.next_status,x.asset_id,x.driver_id from portfleet_v2.request_decision x
  where x.owner_id=r.owner_id and x.request_id=r.record_id order by x.sequence_no desc limit 1
 ) d on true left join lateral (
  select x.operation_id,x.kind,x.asset_id,x.driver_id from portfleet_v2.trip_event x
  where x.owner_id=r.owner_id and x.request_id=r.record_id order by x.sequence_no desc limit 1
 ) t on true where r.owner_id=p_owner
$$;
revoke all on function portfleet_v2.effective_requests(uuid) from public,anon,authenticated;

create function portfleet_v2_api.move_trip(p_owner uuid,p_operation uuid,p_request text,p_kind text,p_meter numeric)
returns bigint language plpgsql security definer set search_path='' as $$
declare v_actor uuid; v_old portfleet_v2.trip_event%rowtype; v_r record;
 v_a portfleet_v2.assets%rowtype; v_seq bigint; v_meter numeric; v_start numeric;
 v_today date:=(now() at time zone 'Asia/Damascus')::date;
begin
 v_actor:=portfleet_v2.lock_operation_workspace(p_owner);
 if p_operation is null or p_request is null or btrim(p_request)='' or p_kind is null or p_kind not in ('dispatch','return')
 or p_meter is null or p_meter::text in ('NaN','Infinity','-Infinity') or p_meter<0
 then raise exception 'INVALID_TRIP_MOVEMENT' using errcode='22023';end if;
 select * into v_old from portfleet_v2.trip_event where owner_id=p_owner and operation_id=p_operation;
 if found then
  if v_old.actor_id is distinct from v_actor or v_old.request_id is distinct from p_request
   or v_old.kind is distinct from p_kind or v_old.meter is distinct from p_meter then
   raise exception 'IDEMPOTENCY_CONFLICT' using errcode='22023';end if;
  return v_old.sequence_no;
 end if;
 select * into v_r from portfleet_v2.effective_requests(p_owner) where request_id=p_request;
 if not found then raise exception 'REQUEST_NOT_FOUND' using errcode='22023';end if;
 if (p_kind='dispatch' and v_r.status<>'معتمد') or (p_kind='return' and v_r.status<>'منطلق') then
  raise exception 'TRIP_STATUS_CONFLICT' using errcode='40001';end if;
 select * into v_a from portfleet_v2.assets where owner_id=p_owner and record_id=v_r.asset_id;
 if not found or v_a.kind<>'سيارة خدمة' or v_r.driver_id is null then
  raise exception 'INVALID_TRIP_ASSET' using errcode='22023';end if;
 select greatest(v_a.meter,coalesce(max(meter),0)) into v_meter
 from portfleet_v2.trip_event where owner_id=p_owner and asset_id=v_r.asset_id;
 if v_meter::text in ('NaN','Infinity','-Infinity') or p_meter<v_meter then
  raise exception 'METER_REGRESSION' using errcode='22023';end if;
 if p_kind='dispatch' then
  if v_a.status<>'جاهزة' or v_a.safe<>'نعم'
  or exists(select 1 from portfleet_v2.work w where w.owner_id=p_owner and w.asset_id=v_r.asset_id
  and portfleet_v2.effective_work_status(p_owner,w.record_id)<>'مغلق') then
   raise exception 'VEHICLE_NOT_READY' using errcode='22023';end if;
  if not exists(select 1 from portfleet_v2.staff s where s.owner_id=p_owner and s.record_id=v_r.driver_id
   and s.payload->>'role'='سائق' and s.payload->>'qual'='سيارة خدمة' and s.expiry>=greatest(v_today,v_r.end_at::date)) then
   raise exception 'DRIVER_NOT_QUALIFIED' using errcode='22023';end if;
  if exists(select 1 from portfleet_v2.effective_requests(p_owner) x where x.request_id<>p_request
   and x.status='منطلق' and (x.asset_id=v_r.asset_id or x.driver_id=v_r.driver_id)) then
   raise exception 'ACTIVE_TRIP_CONFLICT' using errcode='22023';end if;
 else
  -- Legacy open trips require explicit reconciliation before closing in V2.
  select meter into v_start from portfleet_v2.trip_event where owner_id=p_owner and request_id=p_request and kind='dispatch';
  if not found then raise exception 'LEGACY_TRIP_RECONCILIATION_REQUIRED' using errcode='22023';end if;
  if p_meter<v_start then raise exception 'METER_REGRESSION' using errcode='22023';end if;
 end if;
 select coalesce(max(sequence_no),0)+1 into v_seq from portfleet_v2.trip_event where owner_id=p_owner;
 insert into portfleet_v2.trip_event(owner_id,operation_id,sequence_no,request_id,asset_id,driver_id,kind,meter,actor_id)
 values(p_owner,p_operation,v_seq,p_request,v_r.asset_id,v_r.driver_id,p_kind,p_meter,v_actor);
 insert into portfleet_v2.server_audit(owner_id,actor_id,action,operation_id,sequence_no,detail)
 values(p_owner,v_actor,'trip.move',p_operation,v_seq,jsonb_build_object('request',p_request,'asset',v_r.asset_id,'driver',v_r.driver_id,'kind',p_kind,'meter',p_meter));
 return v_seq;
end; $$;
revoke all on function portfleet_v2_api.move_trip(uuid,uuid,text,text,numeric) from public,anon,authenticated;
grant execute on function portfleet_v2_api.move_trip(uuid,uuid,text,text,numeric) to authenticated;
commit;

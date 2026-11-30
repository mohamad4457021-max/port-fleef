-- 015: staged reservation decisions and crane shift registration.
-- Owner only. No dispatch/return, vehicle release or production cutover.
begin;
alter table portfleet_v2.server_audit drop constraint server_audit_action_check;
alter table portfleet_v2.server_audit add constraint server_audit_action_check check(action in
 ('fuel.post','inventory.post','access.set','maintenance.advance','request.decide','crane.register'));

create table portfleet_v2.request_decision (
 owner_id uuid not null references portfleet_v2.api_workspace(owner_id),
 operation_id uuid not null, sequence_no bigint not null check(sequence_no>0),
 request_id text not null, previous_status text not null, next_status text not null,
 asset_id text, driver_id text, actor_id uuid not null,
 occurred_at timestamptz not null default clock_timestamp(),
 primary key(owner_id,operation_id), unique(owner_id,sequence_no),
 foreign key(owner_id,request_id) references portfleet_v2.requests(owner_id,record_id),
 foreign key(owner_id,asset_id) references portfleet_v2.assets(owner_id,record_id),
 foreign key(owner_id,driver_id) references portfleet_v2.staff(owner_id,record_id),
 check ((previous_status='معلق' and next_status='معتمد' and asset_id is not null and driver_id is not null)
 or (previous_status in ('معلق','معتمد') and next_status='مرفوض' and asset_id is null and driver_id is null))
);
alter table portfleet_v2.request_decision enable row level security;
revoke all on portfleet_v2.request_decision from public,anon,authenticated;
create index request_decision_latest_idx on portfleet_v2.request_decision(owner_id,request_id,sequence_no desc);
create trigger request_decision_append_only before update or delete or truncate on portfleet_v2.request_decision
 for each statement execute function portfleet_v2.reject_audit_mutation();

create function portfleet_v2.effective_requests(p_owner uuid)
returns table(request_id text,status text,asset_id text,driver_id text,start_at timestamp,end_at timestamp)
language sql stable security invoker set search_path='' as $$
 select r.record_id,coalesce(d.next_status,r.status),
 case when d.operation_id is null then r.asset_id else d.asset_id end,
 case when d.operation_id is null then r.driver_id else d.driver_id end,r.start_at,r.end_at
 from portfleet_v2.requests r left join lateral (
  select x.operation_id,x.next_status,x.asset_id,x.driver_id from portfleet_v2.request_decision x
  where x.owner_id=r.owner_id and x.request_id=r.record_id order by x.sequence_no desc limit 1
 ) d on true where r.owner_id=p_owner
$$;
revoke all on function portfleet_v2.effective_requests(uuid) from public,anon,authenticated;

-- Shared lock order with the existing audited API: permission, source, staged workspace.
create function portfleet_v2.lock_operation_workspace(p_owner uuid)
returns uuid language plpgsql security invoker set search_path='' as $$
declare v_actor uuid; v_source bigint; v_stage bigint;
begin
 v_actor:=portfleet_v2.require_actor(p_owner,'owner');
 select revision into v_source from public.portfleet_state where owner_id=p_owner for share;
 select source_revision into v_stage from portfleet_v2.workspace where owner_id=p_owner for update;
 if v_source is null or v_stage is null or v_source<>v_stage then
  raise exception 'STALE_OR_MISSING_STAGE' using errcode='40001';end if;
 return v_actor;
end; $$;
revoke all on function portfleet_v2.lock_operation_workspace(uuid) from public,anon,authenticated;

create function portfleet_v2_api.decide_request(p_owner uuid,p_operation uuid,p_request text,p_expected text,p_next text,p_asset text,p_driver text)
returns bigint language plpgsql security definer set search_path='' as $$
declare v_actor uuid; v_old portfleet_v2.request_decision%rowtype; v_r record; v_seq bigint;
 v_today date:=(now() at time zone 'Asia/Damascus')::date;
begin
 v_actor:=portfleet_v2.lock_operation_workspace(p_owner);
 if p_operation is null or p_request is null or btrim(p_request)='' or p_expected is null or p_next is null
 or not ((p_expected='معلق' and p_next='معتمد' and p_asset is not null and p_driver is not null)
 or (p_expected in ('معلق','معتمد') and p_next='مرفوض' and p_asset is null and p_driver is null)) then
  raise exception 'INVALID_REQUEST_DECISION' using errcode='22023';end if;
 select * into v_old from portfleet_v2.request_decision where owner_id=p_owner and operation_id=p_operation;
 if found then
  if v_old.actor_id is distinct from v_actor or v_old.request_id is distinct from p_request
  or v_old.previous_status is distinct from p_expected or v_old.next_status is distinct from p_next
  or v_old.asset_id is distinct from p_asset or v_old.driver_id is distinct from p_driver then
   raise exception 'IDEMPOTENCY_CONFLICT' using errcode='22023';end if;
  return v_old.sequence_no;
 end if;
 select * into v_r from portfleet_v2.effective_requests(p_owner) where request_id=p_request;
 if not found then raise exception 'REQUEST_NOT_FOUND' using errcode='22023';end if;
 if v_r.status<>p_expected then raise exception 'REQUEST_STATUS_CONFLICT' using errcode='40001';end if;
 if p_next='معتمد' then
  if not exists(select 1 from portfleet_v2.assets a where a.owner_id=p_owner and a.record_id=p_asset
    and a.kind='سيارة خدمة' and a.status='جاهزة' and a.safe='نعم')
  or exists(select 1 from portfleet_v2.work w where w.owner_id=p_owner and w.asset_id=p_asset
    and portfleet_v2.effective_work_status(p_owner,w.record_id)<>'مغلق') then
   raise exception 'VEHICLE_NOT_READY' using errcode='22023';end if;
  if not exists(select 1 from portfleet_v2.staff s where s.owner_id=p_owner and s.record_id=p_driver
    and s.payload->>'role'='سائق' and s.payload->>'qual'='سيارة خدمة'
    and s.expiry>=greatest(v_today,v_r.end_at::date)) then
   raise exception 'DRIVER_NOT_QUALIFIED' using errcode='22023';end if;
  if exists(select 1 from portfleet_v2.effective_requests(p_owner) x where x.request_id<>p_request
   and x.status in ('معتمد','منطلق') and (x.asset_id=p_asset or x.driver_id=p_driver)
   and (x.status='منطلق' or (x.start_at<v_r.end_at and v_r.start_at<x.end_at))) then
   raise exception 'REQUEST_BOOKING_CONFLICT' using errcode='22023';end if;
 end if;
 select coalesce(max(sequence_no),0)+1 into v_seq from portfleet_v2.request_decision where owner_id=p_owner;
 insert into portfleet_v2.request_decision(owner_id,operation_id,sequence_no,request_id,previous_status,next_status,asset_id,driver_id,actor_id)
 values(p_owner,p_operation,v_seq,p_request,p_expected,p_next,p_asset,p_driver,v_actor);
 insert into portfleet_v2.server_audit(owner_id,actor_id,action,operation_id,sequence_no,detail)
 values(p_owner,v_actor,'request.decide',p_operation,v_seq,jsonb_build_object('request',p_request,'previous',p_expected,'next',p_next,'asset',p_asset,'driver',p_driver));
 return v_seq;
end; $$;
revoke all on function portfleet_v2_api.decide_request(uuid,uuid,text,text,text,text,text) from public,anon,authenticated;
grant execute on function portfleet_v2_api.decide_request(uuid,uuid,text,text,text,text,text) to authenticated;

create table portfleet_v2.crane_registration (
 owner_id uuid not null references portfleet_v2.api_workspace(owner_id),
 operation_id uuid not null, sequence_no bigint not null check(sequence_no>0),
 asset_id text not null, operator_id text not null, shift_date date not null,
 shift text not null check(shift in ('أ','ب','ج')),
 work_hours numeric not null, wait_hours numeric not null, down_hours numeric not null,
 tonnes numeric not null, fuel_litres numeric not null, actor_id uuid not null,
 occurred_at timestamptz not null default clock_timestamp(),
 primary key(owner_id,operation_id),unique(owner_id,sequence_no),
 unique(owner_id,asset_id,shift_date,shift),unique(owner_id,operator_id,shift_date,shift),
 foreign key(owner_id,asset_id) references portfleet_v2.assets(owner_id,record_id),
 foreign key(owner_id,operator_id) references portfleet_v2.staff(owner_id,record_id),
 check(work_hours>=0 and wait_hours>=0 and down_hours>=0 and work_hours+wait_hours+down_hours<=12),
 check(tonnes>=0 and fuel_litres>=0 and (work_hours>0 or tonnes=0))
);
alter table portfleet_v2.crane_registration enable row level security;
revoke all on portfleet_v2.crane_registration from public,anon,authenticated;
create trigger crane_registration_append_only before update or delete or truncate on portfleet_v2.crane_registration
 for each statement execute function portfleet_v2.reject_audit_mutation();

create function portfleet_v2_api.register_crane(p_owner uuid,p_operation uuid,p_asset text,p_operator text,p_date date,p_shift text,
 p_work numeric,p_wait numeric,p_down numeric,p_tonnes numeric,p_fuel numeric)
returns bigint language plpgsql security definer set search_path='' as $$
declare v_actor uuid; v_seq bigint; v_old portfleet_v2.crane_registration%rowtype;
 v_today date:=(now() at time zone 'Asia/Damascus')::date;
begin
 v_actor:=portfleet_v2.lock_operation_workspace(p_owner);
 if p_operation is null or p_asset is null or p_operator is null or p_date is null or not isfinite(p_date) or p_date>v_today
 or p_shift is null or p_shift not in ('أ','ب','ج')
 or exists(select 1 from unnest(array[p_work,p_wait,p_down,p_tonnes,p_fuel]) n
 where n is null or n::text in ('NaN','Infinity','-Infinity') or n<0)
 or p_work+p_wait+p_down>12 or (p_work=0 and p_tonnes<>0) then
  raise exception 'INVALID_CRANE_SHIFT' using errcode='22023';end if;
 select * into v_old from portfleet_v2.crane_registration where owner_id=p_owner and operation_id=p_operation;
 if found then
  if v_old.actor_id is distinct from v_actor or v_old.asset_id is distinct from p_asset or v_old.operator_id is distinct from p_operator
  or v_old.shift_date is distinct from p_date or v_old.shift is distinct from p_shift
  or v_old.work_hours is distinct from p_work or v_old.wait_hours is distinct from p_wait or v_old.down_hours is distinct from p_down
  or v_old.tonnes is distinct from p_tonnes or v_old.fuel_litres is distinct from p_fuel then
   raise exception 'IDEMPOTENCY_CONFLICT' using errcode='22023';end if;
  return v_old.sequence_no;
 end if;
 if not exists(select 1 from portfleet_v2.assets a where a.owner_id=p_owner and a.record_id=p_asset
  and a.kind='رافعة' and a.status='جاهزة' and a.safe='نعم')
 or exists(select 1 from portfleet_v2.work w where w.owner_id=p_owner and w.asset_id=p_asset
  and portfleet_v2.effective_work_status(p_owner,w.record_id)<>'مغلق') then
  raise exception 'CRANE_NOT_READY' using errcode='22023';end if;
 if not exists(select 1 from portfleet_v2.staff s where s.owner_id=p_owner and s.record_id=p_operator
  and s.payload->>'role'='مشغل' and s.payload->>'qual'='رافعة' and s.expiry>=v_today) then
  raise exception 'OPERATOR_NOT_QUALIFIED' using errcode='22023';end if;
 if exists(select 1 from portfleet_v2.cranes c where c.owner_id=p_owner and c.shift_date=p_date and c.shift=p_shift
  and (c.asset_id=p_asset or c.operator_id=p_operator))
 or exists(select 1 from portfleet_v2.crane_registration c where c.owner_id=p_owner and c.shift_date=p_date and c.shift=p_shift
  and (c.asset_id=p_asset or c.operator_id=p_operator)) then
  raise exception 'CRANE_SHIFT_CONFLICT' using errcode='22023';end if;
 select coalesce(max(sequence_no),0)+1 into v_seq from portfleet_v2.crane_registration where owner_id=p_owner;
 insert into portfleet_v2.crane_registration(owner_id,operation_id,sequence_no,asset_id,operator_id,shift_date,shift,work_hours,wait_hours,down_hours,tonnes,fuel_litres,actor_id)
 values(p_owner,p_operation,v_seq,p_asset,p_operator,p_date,p_shift,p_work,p_wait,p_down,p_tonnes,p_fuel,v_actor);
 insert into portfleet_v2.server_audit(owner_id,actor_id,action,operation_id,sequence_no,detail)
 values(p_owner,v_actor,'crane.register',p_operation,v_seq,jsonb_build_object('asset',p_asset,'operator',p_operator,'date',p_date,'shift',p_shift,'work',p_work,'wait',p_wait,'down',p_down,'tonnes',p_tonnes,'fuel',p_fuel));
 return v_seq;
end; $$;
revoke all on function portfleet_v2_api.register_crane(uuid,uuid,text,text,date,text,numeric,numeric,numeric,numeric,numeric) from public,anon,authenticated;
grant execute on function portfleet_v2_api.register_crane(uuid,uuid,text,text,date,text,numeric,numeric,numeric,numeric,numeric) to authenticated;
commit;

-- STAGED ONLY. No production activation or grants. Uses existing typed V2 rows.
-- The legacy snapshot is a frozen migration checkpoint once native mode is enabled.
create table portfleet_v2.native_workspace(
 owner_id uuid primary key references portfleet_v2.workspace(owner_id),
 revision bigint not null check(revision>0),
 checkpoint_revision bigint not null check(checkpoint_revision>0),
 enabled boolean not null default false,
 check(revision>=checkpoint_revision)
);
create table portfleet_v2.native_receipt(
 owner_id uuid not null references portfleet_v2.native_workspace(owner_id),
 operation_id uuid not null, actor_id uuid not null,
 expected_revision bigint not null, resulting_revision bigint not null,
 action text not null, arguments jsonb not null, recorded_at timestamptz not null default clock_timestamp(),
 primary key(owner_id,operation_id), unique(owner_id,resulting_revision),
 check(resulting_revision=expected_revision+1)
);
alter table portfleet_v2.native_workspace enable row level security;
alter table portfleet_v2.native_receipt enable row level security;
revoke all on portfleet_v2.native_workspace,portfleet_v2.native_receipt from public,anon,authenticated;
create trigger native_receipt_immutable before update or delete or truncate on portfleet_v2.native_receipt
for each statement execute function portfleet_v2.reject_audit_mutation();

-- Existing snapshot writers must fail closed in native mode.
-- Activation must lock the legacy row first and verify a full independent checkpoint.
create function portfleet_v2.block_legacy_native_write() returns trigger
language plpgsql set search_path to '' as $f$
begin
 if exists(select 1 from portfleet_v2.native_workspace w where w.owner_id=case when tg_op='DELETE' then old.owner_id else new.owner_id end and w.enabled)
 then raise exception 'NATIVE_AUTHORITY_REQUIRED' using errcode='55000';end if;
 if tg_op='DELETE' then return old;end if;return new;
end $f$;
create trigger portfleet_00_native_guard before insert or update or delete on public.portfleet_state
for each row execute function portfleet_v2.block_legacy_native_write();

create function portfleet_v2.native_text(p jsonb,k text,maxlen int) returns text
language plpgsql immutable set search_path to '' as $f$
declare v text;
begin
 if jsonb_typeof(p->k) is distinct from 'string' then raise exception 'INVALID_TEXT:%',k using errcode='22023';end if;
 v:=btrim(p->>k);if v='' or char_length(v)>maxlen then raise exception 'INVALID_TEXT:%',k using errcode='22023';end if;return v;
end $f$;
create function portfleet_v2.native_number(p jsonb,k text,positive boolean default false) returns numeric
language plpgsql immutable set search_path to '' as $f$
declare v numeric;
begin
 if jsonb_typeof(p->k) is distinct from 'number' then raise exception 'INVALID_NUMBER:%',k using errcode='22023';end if;
 v:=(p->>k)::numeric;
 if v<0 or (positive and v=0) or v>=100000000000000 or v<>round(v,6) then raise exception 'INVALID_NUMBER:%',k using errcode='22023';end if;
 return v;
end $f$;
create function portfleet_v2.native_date(p jsonb,k text) returns date
language plpgsql immutable set search_path to '' as $f$
declare v text;d date;
begin
 v:=portfleet_v2.native_text(p,k,10);if v!~'^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then raise exception 'INVALID_DATE' using errcode='22023';end if;
 d:=v::date;if not isfinite(d) then raise exception 'INVALID_DATE' using errcode='22023';end if;return d;
end $f$;
create function portfleet_v2.native_time(p jsonb,k text) returns timestamp
language plpgsql immutable set search_path to '' as $f$
declare v text;
begin
 v:=portfleet_v2.native_text(p,k,19);if v!~'^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}(:[0-9]{2})?$' then raise exception 'INVALID_TIME' using errcode='22023';end if;
 return v::timestamp;
end $f$;
create function portfleet_v2.native_fields(p jsonb, fields text[]) returns void
language plpgsql immutable set search_path to '' as $f$
begin
 if jsonb_typeof(p) is distinct from 'object' or octet_length(p::text)>65536 or (p-fields)<>'{}'::jsonb then raise exception 'INVALID_ARGUMENTS' using errcode='22023';end if;
end $f$;
-- Sequence positions remain stable; gaps are allowed after legacy deletions.
create function portfleet_v2.native_position(u uuid,k text) returns bigint
language plpgsql set search_path to '' as $f$
declare n bigint;
begin
 if k not in ('assets','staff','requests','assignments','cranes','fuel','work','plans','parts','moves','oils','audit') then raise exception 'INVALID_SECTION' using errcode='22023';end if;
 execute format('select coalesce(max(source_position),0)+1 from portfleet_v2.%I where owner_id=$1',k) into n using u;
 return n;
end $f$;
-- Private command core: ONLY callable through the owner-checked wrapper, or by
-- database administration during rollback-only tests. No generic row patch.
create function portfleet_v2.native_apply(u uuid,actor uuid,op uuid,expected bigint,action text,p jsonb)
returns bigint language plpgsql set search_path to '' as $f$
declare
 w portfleet_v2.native_workspace%rowtype; receipt portfleet_v2.native_receipt%rowtype;
 a portfleet_v2.assets%rowtype; e portfleet_v2.staff%rowtype; pt portfleet_v2.parts%rowtype;
 job portfleet_v2.work%rowtype; req portfleet_v2.requests%rowtype; ass portfleet_v2.assignments%rowtype;
 rid text:=op::text; aid text; eid text; pid text; wid text; ref text; kind text; label text;
 day date; today date:=(now() at time zone 'Asia/Damascus')::date; start_at timestamp; end_at timestamp;
 q numeric; m numeric; cost numeric; interval_n numeric; x numeric; y numeric; z numeric; tons numeric; f numeric; price numeric; newqty numeric; payload jsonb;
begin
 if u is null or actor is distinct from u or not exists(select 1 from public.portfleet_owner o where o.user_id=u) then raise exception 'OWNER_REQUIRED' using errcode='42501';end if;
 if op is null or expected is null or expected<1 or action is null or jsonb_typeof(p) is distinct from 'object' or octet_length(p::text)>65536 then raise exception 'INVALID_COMMAND' using errcode='22023';end if;
 select * into w from portfleet_v2.native_workspace where owner_id=u for update;
 if not found or not w.enabled then raise exception 'NATIVE_NOT_ENABLED' using errcode='55000';end if;
 select * into receipt from portfleet_v2.native_receipt where owner_id=u and operation_id=op;
 if found then
  if receipt.actor_id<>actor or receipt.expected_revision<>expected or receipt.action<>action or receipt.arguments is distinct from p then raise exception 'OPERATION_ID_REUSE' using errcode='22023';end if;
  return receipt.resulting_revision;
 end if;
 if expected<>w.revision then raise exception 'REVISION_CONFLICT' using errcode='40001';end if;

 if action='fuel.post' then
  perform portfleet_v2.native_fields(p,array['kind','asset','date','qty','meter','note','unitCost']);
  kind:=portfleet_v2.native_text(p,'kind',10);day:=portfleet_v2.native_date(p,'date');q:=portfleet_v2.native_number(p,'qty',true);m:=portfleet_v2.native_number(p,'meter');ref:=portfleet_v2.native_text(p,'note',500);
  if day>today or kind not in ('استلام','صرف') then raise exception 'INVALID_FUEL' using errcode='22023';end if;
  if kind='صرف' then
   aid:=portfleet_v2.native_text(p,'asset',128);
   select * into a from portfleet_v2.assets where owner_id=u and record_id=aid;
   if not found or m<a.meter or (a.tank>0 and q>a.tank) then raise exception 'INVALID_FUEL_ASSET_OR_METER' using errcode='22023';end if;
  else
   if coalesce(p->>'asset','')<>'' or m<>0 or p?'unitCost' then raise exception 'INVALID_FUEL_RECEIPT' using errcode='22023';end if;aid:=null;
  end if;
  if p?'unitCost' then price:=portfleet_v2.native_number(p,'unitCost');end if;
  if exists(with ledger as (
   select f.movement_date d,case when f.kind='استلام' then f.qty else -f.qty end amount from portfleet_v2.fuel f where f.owner_id=u
   union all select day,case when kind='استلام' then q else -q end
  ),daily as(select d,sum(amount) amount from ledger group by d), running as(select sum(amount) over(order by d) balance from daily) select 1 from running where balance<0)
  then raise exception 'INSUFFICIENT_HISTORICAL_FUEL' using errcode='22023';end if;
  payload:=jsonb_build_object('id',rid,'kind',kind,'asset',coalesce(aid,''),'date',day,'qty',q,'meter',m,'note',ref);
  if p?'unitCost' then payload:=payload||jsonb_build_object('unitCost',price);end if;
  insert into portfleet_v2.fuel values(u,rid,portfleet_v2.native_position(u,'fuel'),payload,aid,day,kind,q,m);
  if aid is not null then update portfleet_v2.assets set meter=m,payload=jsonb_set(assets.payload,'{meter}',to_jsonb(m)) where owner_id=u and record_id=aid;end if;

 elsif action='inventory.post' then
  perform portfleet_v2.native_fields(p,array['kind','part','work','qty','ref','date']);
  kind:=portfleet_v2.native_text(p,'kind',10);pid:=portfleet_v2.native_text(p,'part',128);q:=portfleet_v2.native_number(p,'qty',true);ref:=portfleet_v2.native_text(p,'ref',500);day:=portfleet_v2.native_date(p,'date');
  if kind not in ('استلام','صرف') or day>today then raise exception 'INVALID_INVENTORY' using errcode='22023';end if;
  select * into pt from portfleet_v2.parts where owner_id=u and record_id=pid;
  if not found then raise exception 'PART_NOT_FOUND' using errcode='22023';end if;
  if kind='صرف' then
   wid:=portfleet_v2.native_text(p,'work',128);
   select * into job from portfleet_v2.work where owner_id=u and record_id=wid;
   if not found or job.status not in ('معتمد','قيد الإصلاح') then raise exception 'WORK_NOT_APPROVED' using errcode='22023';end if;
   select * into a from portfleet_v2.assets where owner_id=u and record_id=job.asset_id;
   if not found or pt.payload->>'compat' is distinct from a.kind then raise exception 'INCOMPATIBLE_PART' using errcode='22023';end if;
  else
   if coalesce(p->>'work','')<>'' then raise exception 'INVALID_RECEIPT' using errcode='22023';end if;wid:=null;
  end if;
  newqty:=pt.qty+case when kind='استلام' then q else -q end;
  if newqty<0 then raise exception 'INSUFFICIENT_PART_STOCK' using errcode='22023';end if;
  payload:=jsonb_build_object('id',rid,'kind',kind,'part',pid,'work',coalesce(wid,''),'qty',q,'cost',pt.unit_cost,'date',day,'ref',ref);
  insert into portfleet_v2.moves values(u,rid,portfleet_v2.native_position(u,'moves'),payload,pid,wid,day,kind,q,pt.unit_cost);
  update portfleet_v2.parts set qty=newqty,payload=jsonb_set(parts.payload,'{qty}',to_jsonb(newqty)) where owner_id=u and record_id=pid;

 elsif action='oil.post' then
  perform portfleet_v2.native_fields(p,array['asset','oil','date','meter','qty','interval','nextDate','cost','ref']);
  aid:=portfleet_v2.native_text(p,'asset',128);kind:=portfleet_v2.native_text(p,'oil',40);day:=portfleet_v2.native_date(p,'date');m:=portfleet_v2.native_number(p,'meter');q:=portfleet_v2.native_number(p,'qty',true);interval_n:=portfleet_v2.native_number(p,'interval',true);cost:=portfleet_v2.native_number(p,'cost');ref:=portfleet_v2.native_text(p,'ref',500);
  select * into a from portfleet_v2.assets where owner_id=u and record_id=aid;
  if not found or m<a.meter or day>today or kind not in ('زيت المحرك','زيت الهيدروليك','زيت ناقل الحركة','زيت آخر') or exists(select 1 from portfleet_v2.oils o where o.owner_id=u and o.asset_id=aid and o.oil_type=kind and (o.changed_on>day or o.meter>m)) then raise exception 'INVALID_OIL_SEQUENCE' using errcode='22023';end if;
  if coalesce(p->>'nextDate','')<>'' and portfleet_v2.native_date(p,'nextDate')<=day then raise exception 'INVALID_NEXT_DATE' using errcode='22023';end if;
  payload:=jsonb_build_object('id',rid,'asset',aid,'oil',kind,'date',day,'meter',m,'qty',q,'interval',interval_n,'cost',cost,'ref',ref,'nextDate',coalesce(p->>'nextDate',''));
  insert into portfleet_v2.oils values(u,rid,portfleet_v2.native_position(u,'oils'),payload,aid,kind,day,m,q,interval_n,cost);
  update portfleet_v2.assets set meter=m,payload=jsonb_set(assets.payload,'{meter}',to_jsonb(m)) where owner_id=u and record_id=aid;

 elsif action='crane.post' then
  perform portfleet_v2.native_fields(p,array['asset','operator','date','shift','work','wait','down','tons','fuel']);
  aid:=portfleet_v2.native_text(p,'asset',128);eid:=portfleet_v2.native_text(p,'operator',128);day:=portfleet_v2.native_date(p,'date');label:=portfleet_v2.native_text(p,'shift',1);
  x:=portfleet_v2.native_number(p,'work');y:=portfleet_v2.native_number(p,'wait');z:=portfleet_v2.native_number(p,'down');tons:=portfleet_v2.native_number(p,'tons');f:=portfleet_v2.native_number(p,'fuel');
  select * into a from portfleet_v2.assets where owner_id=u and record_id=aid;
  if not found or a.kind<>'رافعة' or a.safe<>'نعم' or a.status not in ('جاهزة','قيد التشغيل') then raise exception 'CRANE_UNAVAILABLE' using errcode='22023';end if;
  select * into e from portfleet_v2.staff where owner_id=u and record_id=eid;
  if not found or e.payload->>'role' is distinct from 'مشغل' or e.payload->>'qual' is distinct from 'رافعة' or e.expiry is null or e.expiry<day or day>today or label not in ('أ','ب','ج') or x+y+z>12 or (x=0 and tons<>0) then raise exception 'INVALID_CRANE_SHIFT' using errcode='22023';end if;
  if exists(select 1 from portfleet_v2.cranes c where c.owner_id=u and c.shift_date=day and c.shift=label and (c.asset_id=aid or c.operator_id=eid)) then raise exception 'DUPLICATE_CRANE_SHIFT' using errcode='22023';end if;
  payload:=jsonb_build_object('id',rid,'asset',aid,'operator',eid,'date',day,'shift',label,'work',x,'wait',y,'down',z,'tons',tons,'fuel',f);
  insert into portfleet_v2.cranes values(u,rid,portfleet_v2.native_position(u,'cranes'),payload,aid,eid,day,label,x,y,z,tons,f);

 elsif action='assignment.new' then
  perform portfleet_v2.native_fields(p,array['asset','holder','decision','date','quota']);
  aid:=portfleet_v2.native_text(p,'asset',128);day:=portfleet_v2.native_date(p,'date');q:=portfleet_v2.native_number(p,'quota');label:=portfleet_v2.native_text(p,'holder',500);ref:=portfleet_v2.native_text(p,'decision',500);
  select * into a from portfleet_v2.assets where owner_id=u and record_id=aid;
  if not found or a.kind<>'سيارة مخصصة' or a.safe<>'نعم' or a.status<>'جاهزة' or day>today or exists(select 1 from portfleet_v2.assignments t where t.owner_id=u and t.asset_id=aid and (t.returned_on is null or t.returned_on>day)) then raise exception 'ASSIGNMENT_CONFLICT' using errcode='22023';end if;
  payload:=jsonb_build_object('id',rid,'asset',aid,'holder',label,'decision',ref,'date',day,'quota',q,'returned','');
  insert into portfleet_v2.assignments values(u,rid,portfleet_v2.native_position(u,'assignments'),payload,aid,day,null,q);

 elsif action='assignment.end' then
  perform portfleet_v2.native_fields(p,array['id','returned']);
  aid:=portfleet_v2.native_text(p,'id',128);day:=portfleet_v2.native_date(p,'returned');
  select * into ass from portfleet_v2.assignments where owner_id=u and record_id=aid;
  if not found or ass.returned_on is not null or day<ass.assigned_on or day>today then raise exception 'INVALID_ASSIGNMENT_END' using errcode='22023';end if;
  update portfleet_v2.assignments set returned_on=day,payload=jsonb_set(assignments.payload,'{returned}',to_jsonb(day)) where owner_id=u and record_id=aid;

 elsif action='request.new' then
  perform portfleet_v2.native_fields(p,array['dept','purpose','start','end']);
  label:=portfleet_v2.native_text(p,'dept',500);ref:=portfleet_v2.native_text(p,'purpose',500);start_at:=portfleet_v2.native_time(p,'start');end_at:=portfleet_v2.native_time(p,'end');
  if end_at<=start_at then raise exception 'INVALID_REQUEST_INTERVAL' using errcode='22023';end if;
  payload:=jsonb_build_object('id',rid,'dept',label,'purpose',ref,'start',p->>'start','end',p->>'end','status','معلق');
  insert into portfleet_v2.requests values(u,rid,portfleet_v2.native_position(u,'requests'),payload,null,null,'معلق',start_at,end_at);

 elsif action in ('request.approve','request.dispatch','request.return','request.reject') then
  if action='request.approve' then perform portfleet_v2.native_fields(p,array['id','asset','driver']);
  elsif action='request.dispatch' then perform portfleet_v2.native_fields(p,array['id','startMeter']);
  elsif action='request.return' then perform portfleet_v2.native_fields(p,array['id','endMeter']);
  else perform portfleet_v2.native_fields(p,array['id']);end if;
  pid:=portfleet_v2.native_text(p,'id',128);
  select * into req from portfleet_v2.requests where owner_id=u and record_id=pid;
  if not found then raise exception 'REQUEST_NOT_FOUND' using errcode='22023';end if;
  if action='request.reject' then
   if req.status not in ('معلق','معتمد') then raise exception 'INVALID_REQUEST_STATE' using errcode='22023';end if;
   update portfleet_v2.requests set status='مرفوض',payload=jsonb_set(requests.payload,'{status}','"مرفوض"') where owner_id=u and record_id=pid;
  elsif action='request.return' then
   if req.status<>'منطلق' then raise exception 'INVALID_REQUEST_STATE' using errcode='22023';end if;
   select * into a from portfleet_v2.assets where owner_id=u and record_id=req.asset_id;
   m:=portfleet_v2.native_number(p,'endMeter');
   if not found or a.status<>'قيد التشغيل' or m<a.meter or m<(req.payload->>'startMeter')::numeric then raise exception 'INVALID_RETURN_METER' using errcode='22023';end if;
   label:=case when a.safe='نعم' then 'جاهزة' else 'متوقفة' end;
   update portfleet_v2.requests set status='مغلق',payload=requests.payload||jsonb_build_object('status','مغلق','endMeter',m,'backAt',clock_timestamp()) where owner_id=u and record_id=pid;
   update portfleet_v2.assets set meter=m,status=label,payload=assets.payload||jsonb_build_object('meter',m,'status',label) where owner_id=u and record_id=a.record_id;
  else
   if action='request.approve' then
    if req.status<>'معلق' then raise exception 'INVALID_REQUEST_STATE' using errcode='22023';end if;
    aid:=portfleet_v2.native_text(p,'asset',128);eid:=portfleet_v2.native_text(p,'driver',128);
   else
    if req.status<>'معتمد' then raise exception 'INVALID_REQUEST_STATE' using errcode='22023';end if;aid:=req.asset_id;eid:=req.driver_id;
   end if;
   select * into a from portfleet_v2.assets where owner_id=u and record_id=aid;
   if not found or a.kind<>'سيارة خدمة' or a.safe<>'نعم' or a.status<>'جاهزة' or exists(select 1 from portfleet_v2.work t where t.owner_id=u and t.asset_id=aid and t.status<>'مغلق') then raise exception 'SERVICE_ASSET_UNAVAILABLE' using errcode='22023';end if;
   select * into e from portfleet_v2.staff where owner_id=u and record_id=eid;
   if not found or e.payload->>'role' is distinct from 'سائق' or e.payload->>'qual' is distinct from 'سيارة خدمة' or e.expiry is null or e.expiry<greatest(today,req.start_at::date) then raise exception 'DRIVER_NOT_QUALIFIED' using errcode='22023';end if;
   if exists(select 1 from portfleet_v2.requests t where t.owner_id=u and t.record_id<>pid and t.status in ('معتمد','منطلق') and (t.asset_id=aid or t.driver_id=eid) and ((t.start_at<req.end_at and req.start_at<t.end_at) or (action='request.dispatch' and t.status='منطلق'))) then raise exception 'BOOKING_CONFLICT' using errcode='22023';end if;
   if action='request.approve' then update portfleet_v2.requests set status='معتمد',asset_id=aid,driver_id=eid,payload=requests.payload||jsonb_build_object('status','معتمد','asset',aid,'driver',eid) where owner_id=u and record_id=pid;
   else
    m:=portfleet_v2.native_number(p,'startMeter');if m<a.meter then raise exception 'METER_REGRESSION' using errcode='22023';end if;
    update portfleet_v2.requests set status='منطلق',payload=requests.payload||jsonb_build_object('status','منطلق','startMeter',m,'outAt',clock_timestamp()) where owner_id=u and record_id=pid;
    update portfleet_v2.assets set meter=m,status='قيد التشغيل',payload=assets.payload||jsonb_build_object('meter',m,'status','قيد التشغيل') where owner_id=u and record_id=aid;
   end if;
  end if;
 else raise exception 'UNSUPPORTED_COMMAND' using errcode='22023';
 end if;
 update portfleet_v2.native_workspace set revision=w.revision+1 where owner_id=u;
 insert into portfleet_v2.native_receipt(owner_id,operation_id,actor_id,expected_revision,resulting_revision,action,arguments) values(u,op,actor,expected,w.revision+1,action,p);
 return w.revision+1;
end $f$;

-- Public wrapper is deliberately inaccessible until activation and authorization tests.
create function public.portfleet_native_submit(p_operation uuid,p_expected bigint,p_action text,p_arguments jsonb)
returns bigint language plpgsql security definer set search_path to '' as $f$
declare u uuid:=auth.uid();
begin
 if not portfleet_guard.owner_active() then raise exception 'OWNER_REQUIRED' using errcode='42501';end if;
 return portfleet_v2.native_apply(u,u,p_operation,p_expected,p_action,p_arguments);
end $f$;
revoke all on function public.portfleet_native_submit(uuid,bigint,text,jsonb) from public,anon,authenticated;
revoke all on function portfleet_v2.native_apply(uuid,uuid,uuid,bigint,text,jsonb),portfleet_v2.native_position(uuid,text),portfleet_v2.native_text(jsonb,text,int),portfleet_v2.native_number(jsonb,text,boolean),portfleet_v2.native_date(jsonb,text),portfleet_v2.native_time(jsonb,text),portfleet_v2.native_fields(jsonb,text[]),portfleet_v2.block_legacy_native_write() from public,anon,authenticated;

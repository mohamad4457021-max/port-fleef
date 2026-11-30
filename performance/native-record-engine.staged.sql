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

create table portfleet_v2.native_deleted(
 owner_id uuid not null references portfleet_v2.native_workspace(owner_id),
 operation_id uuid not null,section text not null,record_id text not null,prior_payload jsonb not null,reason text not null,
 primary key(owner_id,operation_id), foreign key(owner_id,operation_id) references portfleet_v2.native_receipt(owner_id,operation_id) deferrable initially deferred
);
alter table portfleet_v2.native_deleted enable row level security;
revoke all on portfleet_v2.native_deleted from public,anon,authenticated;
create trigger native_deleted_immutable before update or delete or truncate on portfleet_v2.native_deleted for each statement execute function portfleet_v2.reject_audit_mutation();
create function portfleet_v2.native_code(v text) returns text language sql immutable set search_path to '' as $f$
 select lower(regexp_replace(btrim(translate(v,'٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹','01234567890123456789')),'[[:space:]]+',' ','g'))
$f$;
revoke all on function portfleet_v2.native_code(text) from public,anon,authenticated;
create index native_asset_normalized_code on portfleet_v2.assets(owner_id,portfleet_v2.native_code(code));
create index native_staff_normalized_code on portfleet_v2.staff(owner_id,portfleet_v2.native_code(code));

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
<<cmdvars>>
declare
 w portfleet_v2.native_workspace%rowtype; receipt portfleet_v2.native_receipt%rowtype;
 a portfleet_v2.assets%rowtype; e portfleet_v2.staff%rowtype; pt portfleet_v2.parts%rowtype;
 job portfleet_v2.work%rowtype; req portfleet_v2.requests%rowtype; ass portfleet_v2.assignments%rowtype;
 rid text:=op::text; aid text; eid text; pid text; wid text; ref text; kind text; label text;
 day date; today date:=(now() at time zone 'Asia/Damascus')::date; start_at timestamp; end_at timestamp;
 batch_row jsonb; batch_index int;
 q numeric; m numeric; cost numeric; interval_n numeric; x numeric; y numeric; z numeric; tons numeric; f numeric; price numeric; newqty numeric; payload jsonb;
begin
 if u is null or actor is distinct from u or not exists(select 1 from public.portfleet_owner o where o.user_id=u) then raise exception 'OWNER_REQUIRED' using errcode='42501';end if;
 if op is null or expected is null or expected<1 or action is null or jsonb_typeof(p) is distinct from 'object' or octet_length(p::text)>case when action='registry.import' then 3145728 else 65536 end then raise exception 'INVALID_COMMAND' using errcode='22023';end if;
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

 elsif action in ('asset.new','asset.edit') then
  perform portfleet_v2.native_fields(p,array['id','code','type','model','plate','year','serial','department','notes','meter','status','safe','tank','ref']);
  if action='asset.edit' then aid:=portfleet_v2.native_text(p,'id',128);else aid:=rid;if p?'id' then raise exception 'INVALID_ID' using errcode='22023';end if;end if;
  ref:=portfleet_v2.native_text(p,'code',128);kind:=portfleet_v2.native_text(p,'type',40);label:=portfleet_v2.native_text(p,'status',40);eid:=portfleet_v2.native_text(p,'safe',4);
  perform portfleet_v2.native_text(p,'model',500);m:=portfleet_v2.native_number(p,'meter');q:=portfleet_v2.native_number(p,'tank');x:=portfleet_v2.native_number(p,'ref');
  if kind not in ('رافعة','آلية ثقيلة','سيارة خدمة','سيارة مخصصة') or label not in ('جاهزة','قيد التشغيل','صيانة','متوقفة') or eid not in ('نعم','لا') or (label in ('صيانة','متوقفة') and eid<>'لا') then raise exception 'INVALID_ASSET' using errcode='22023';end if;
  if coalesce(p->>'year','')<>'' then
   if (p->>'year') !~ '^[0-9]{4}$' then raise exception 'INVALID_YEAR' using errcode='22023';end if;
   if (p->>'year')::int < 1900 or (p->>'year')::int > extract(year from today)::int+1 then raise exception 'INVALID_YEAR' using errcode='22023';end if;
  end if;
  if exists(select 1 from portfleet_v2.assets t where t.owner_id=u and t.record_id<>aid and portfleet_v2.native_code(t.code)=portfleet_v2.native_code(ref)) then raise exception 'DUPLICATE_CODE' using errcode='22023';end if;
  payload:=(p-'id')||jsonb_build_object('id',aid,'code',ref,'unit',case when kind like 'سيارة%' then 'كم' else 'ساعة' end);
  if action='asset.new' then
   if label='قيد التشغيل' then raise exception 'INVALID_INITIAL_STATUS' using errcode='22023';end if;
   insert into portfleet_v2.assets values(u,aid,portfleet_v2.native_position(u,'assets'),payload,ref,kind,m,q,label,eid);
  else
   select * into a from portfleet_v2.assets where owner_id=u and record_id=aid;
   if not found or m<a.meter then raise exception 'INVALID_ASSET_METER' using errcode='22023';end if;
   if kind<>a.kind and (exists(select 1 from portfleet_v2.requests t where t.owner_id=u and t.asset_id=aid) or exists(select 1 from portfleet_v2.assignments t where t.owner_id=u and t.asset_id=aid) or exists(select 1 from portfleet_v2.cranes t where t.owner_id=u and t.asset_id=aid) or exists(select 1 from portfleet_v2.fuel t where t.owner_id=u and t.asset_id=aid) or exists(select 1 from portfleet_v2.work t where t.owner_id=u and t.asset_id=aid) or exists(select 1 from portfleet_v2.plans t where t.owner_id=u and t.asset_id=aid) or exists(select 1 from portfleet_v2.oils t where t.owner_id=u and t.asset_id=aid)) then raise exception 'ASSET_TYPE_LINKED' using errcode='22023';end if;
   if exists(select 1 from portfleet_v2.work t where t.owner_id=u and t.asset_id=aid and t.status<>'مغلق') and (label<>'صيانة' or eid<>'لا') then raise exception 'OPEN_WORK' using errcode='22023';end if;
   if exists(select 1 from portfleet_v2.requests t where t.owner_id=u and t.asset_id=aid and t.status='منطلق') and (label<>'قيد التشغيل' or eid<>'نعم') then raise exception 'ACTIVE_TRIP' using errcode='22023';end if;
   if label='قيد التشغيل' and a.status<>'قيد التشغيل' then raise exception 'USE_DISPATCH' using errcode='22023';end if;
   update portfleet_v2.assets set code=ref,kind=cmdvars.kind,meter=m,tank=q,status=label,safe=eid,payload=cmdvars.payload where owner_id=u and record_id=aid;
  end if;

 elsif action in ('staff.new','staff.edit') then
  perform portfleet_v2.native_fields(p,array['id','code','name','role','qual','expiry']);
  if action='staff.edit' then eid:=portfleet_v2.native_text(p,'id',128);else eid:=rid;if p?'id' then raise exception 'INVALID_ID' using errcode='22023';end if;end if;
  ref:=portfleet_v2.native_text(p,'code',128);label:=portfleet_v2.native_text(p,'name',500);kind:=portfleet_v2.native_text(p,'role',40);aid:=portfleet_v2.native_text(p,'qual',40);day:=portfleet_v2.native_date(p,'expiry');
  if kind not in ('سائق','مشغل','فني') or aid not in ('رافعة','آلية ثقيلة','سيارة خدمة','سيارة مخصصة') then raise exception 'INVALID_STAFF' using errcode='22023';end if;
  if exists(select 1 from portfleet_v2.staff t where t.owner_id=u and t.record_id<>eid and portfleet_v2.native_code(t.code)=portfleet_v2.native_code(ref)) then raise exception 'DUPLICATE_CODE' using errcode='22023';end if;
  payload:=(p-'id')||jsonb_build_object('id',eid,'code',ref,'name',label);
  if action='staff.new' then insert into portfleet_v2.staff values(u,eid,portfleet_v2.native_position(u,'staff'),payload,ref,label,day);
  else
   if exists(select 1 from portfleet_v2.requests t where t.owner_id=u and t.driver_id=eid and t.status in ('معتمد','منطلق') and (kind<>'سائق' or aid<>'سيارة خدمة' or day<greatest(today,t.start_at::date))) then raise exception 'ACTIVE_DRIVER_QUALIFICATION' using errcode='22023';end if;
   update portfleet_v2.staff set code=ref,name=label,expiry=day,payload=cmdvars.payload where owner_id=u and record_id=eid;if not found then raise exception 'STAFF_NOT_FOUND' using errcode='22023';end if;
  end if;

 elsif action='part.new' then
  perform portfleet_v2.native_fields(p,array['code','name','compat','min','cost']);
  ref:=portfleet_v2.native_text(p,'code',128);label:=portfleet_v2.native_text(p,'name',500);kind:=portfleet_v2.native_text(p,'compat',40);q:=portfleet_v2.native_number(p,'min');cost:=portfleet_v2.native_number(p,'cost');
  if kind not in ('رافعة','آلية ثقيلة','سيارة خدمة','سيارة مخصصة') or exists(select 1 from portfleet_v2.parts t where t.owner_id=u and portfleet_v2.native_code(t.code)=portfleet_v2.native_code(ref)) then raise exception 'INVALID_PART_OR_DUPLICATE_CODE' using errcode='22023';end if;
  insert into portfleet_v2.parts values(u,rid,portfleet_v2.native_position(u,'parts'),p||jsonb_build_object('id',rid,'code',ref,'qty',0),ref,label,0,q,cost);

 elsif action='plan.new' then
  perform portfleet_v2.native_fields(p,array['asset','title','interval','last','due']);
  aid:=portfleet_v2.native_text(p,'asset',128);ref:=portfleet_v2.native_text(p,'title',500);interval_n:=portfleet_v2.native_number(p,'interval',true);m:=portfleet_v2.native_number(p,'last');
  select * into a from portfleet_v2.assets where owner_id=u and record_id=aid;
  if not found or m>a.meter then raise exception 'INVALID_PLAN_METER' using errcode='22023';end if;
  day:=null;if coalesce(p->>'due','')<>'' then day:=portfleet_v2.native_date(p,'due');end if;
  insert into portfleet_v2.plans values(u,rid,portfleet_v2.native_position(u,'plans'),p||jsonb_build_object('id',rid),aid,interval_n,m,day);

 elsif action='work.new' then
  perform portfleet_v2.native_fields(p,array['asset','date','kind','fault','plan']);
  aid:=portfleet_v2.native_text(p,'asset',128);day:=portfleet_v2.native_date(p,'date');kind:=portfleet_v2.native_text(p,'kind',40);ref:=portfleet_v2.native_text(p,'fault',500);
  pid:=nullif(p->>'plan','');if day>today or kind not in ('إصلاحية','وقائية') then raise exception 'INVALID_WORK' using errcode='22023';end if;
  if pid is not null and (kind<>'وقائية' or not exists(select 1 from portfleet_v2.plans t where t.owner_id=u and t.record_id=pid and t.asset_id=aid)) then raise exception 'INVALID_WORK_PLAN' using errcode='22023';end if;
  if not exists(select 1 from portfleet_v2.assets t where t.owner_id=u and t.record_id=aid) or exists(select 1 from portfleet_v2.requests t where t.owner_id=u and t.asset_id=aid and t.status='منطلق') or exists(select 1 from portfleet_v2.work t where t.owner_id=u and t.asset_id=aid and t.status<>'مغلق') then raise exception 'WORK_CONFLICT' using errcode='22023';end if;
  insert into portfleet_v2.work values(u,rid,portfleet_v2.native_position(u,'work'),p||jsonb_build_object('id',rid,'status','بلاغ','cost',0,'plan',coalesce(pid,'')),aid,pid,day,'بلاغ',0);
  update portfleet_v2.assets set status='صيانة',safe='لا',payload=assets.payload||jsonb_build_object('status','صيانة','safe','لا') where owner_id=u and record_id=aid;

 elsif action='work.advance' then
  perform portfleet_v2.native_fields(p,array['id','note','cost','passed']);
  wid:=portfleet_v2.native_text(p,'id',128);ref:=portfleet_v2.native_text(p,'note',500);
  select * into job from portfleet_v2.work where owner_id=u and record_id=wid;
  if not found or job.status='مغلق' then raise exception 'INVALID_WORK_STATE' using errcode='22023';end if;
  label:=case job.status when 'بلاغ' then 'تشخيص' when 'تشخيص' then 'معتمد' when 'معتمد' then 'قيد الإصلاح' when 'قيد الإصلاح' then 'بانتظار الفحص' when 'بانتظار الفحص' then 'مغلق' end;
  cost:=job.cost;if label='بانتظار الفحص' then cost:=portfleet_v2.native_number(p,'cost');elsif p?'cost' then raise exception 'INVALID_COST_STAGE' using errcode='22023';end if;
  if label='مغلق' then
   if p->>'passed' is distinct from 'نعم' then raise exception 'INSPECTION_REQUIRED' using errcode='22023';end if;
   select * into strict a from portfleet_v2.assets where owner_id=u and record_id=job.asset_id;
   update portfleet_v2.assets set status='جاهزة',safe='نعم',payload=assets.payload||jsonb_build_object('status','جاهزة','safe','نعم') where owner_id=u and record_id=a.record_id;
   if job.plan_id is not null then update portfleet_v2.plans set last_meter=a.meter,payload=jsonb_set(plans.payload,'{last}',to_jsonb(a.meter)) where owner_id=u and record_id=job.plan_id;end if;
  elsif p?'passed' then raise exception 'INVALID_INSPECTION_STAGE' using errcode='22023';end if;
  payload:=job.payload||jsonb_build_object('status',label,'cost',cost,'history',coalesce(job.payload->'history','[]')||jsonb_build_array(jsonb_build_object('status',label,'note',ref,'date',clock_timestamp())));
  if label='مغلق' then payload:=payload||jsonb_build_object('closedAt',clock_timestamp());end if;
  update portfleet_v2.work set status=label,cost=cmdvars.cost,payload=cmdvars.payload where owner_id=u and record_id=wid;

 elsif action='part.replace' then
  perform portfleet_v2.native_fields(p,array['asset','part','qty','ref']);
  aid:=portfleet_v2.native_text(p,'asset',128);pid:=portfleet_v2.native_text(p,'part',128);q:=portfleet_v2.native_number(p,'qty',true);ref:=portfleet_v2.native_text(p,'ref',500);
  select * into a from portfleet_v2.assets where owner_id=u and record_id=aid;if not found then raise exception 'ASSET_NOT_FOUND' using errcode='22023';end if;
  select * into pt from portfleet_v2.parts where owner_id=u and record_id=pid;
  if not found or pt.qty<q or pt.payload->>'compat' is distinct from a.kind then raise exception 'INVALID_REPLACEMENT' using errcode='22023';end if;
  wid:=rid||':work';payload:=jsonb_build_object('id',wid,'asset',aid,'date',today,'fault','تبديل قطعة مسجل','kind','إصلاحية','status','مغلق','cost',0,'closedAt',clock_timestamp(),'recordOnly',true);
  insert into portfleet_v2.work values(u,wid,portfleet_v2.native_position(u,'work'),payload,aid,null,today,'مغلق',0);
  payload:=jsonb_build_object('id',rid,'part',pid,'kind','صرف','qty',q,'work',wid,'ref',ref,'cost',pt.unit_cost,'date',today,'replacement',true);
  insert into portfleet_v2.moves values(u,rid,portfleet_v2.native_position(u,'moves'),payload,pid,wid,today,'صرف',q,pt.unit_cost);
  update portfleet_v2.parts set qty=pt.qty-q,payload=jsonb_set(parts.payload,'{qty}',to_jsonb(pt.qty-q)) where owner_id=u and record_id=pid;

 elsif action='record.delete' then
  perform portfleet_v2.native_fields(p,array['section','id','reason']);
  kind:=portfleet_v2.native_text(p,'section',30);aid:=portfleet_v2.native_text(p,'id',128);ref:=portfleet_v2.native_text(p,'reason',500);
  if kind not in ('assets','staff','parts','plans','work','requests','assignments','cranes','fuel','moves','oils') then raise exception 'INVALID_SECTION' using errcode='22023';end if;
  execute format('select payload from portfleet_v2.%I where owner_id=$1 and record_id=$2',kind) into payload using u,aid;
  if payload is null then raise exception 'RECORD_NOT_FOUND' using errcode='22023';end if;
  if kind='requests' and payload->>'status'='منطلق' or kind='work' and payload->>'status'<>'مغلق' or kind='parts' and (payload->>'qty')::numeric<>0 then raise exception 'DELETE_BLOCKED' using errcode='22023';end if;
  if kind='fuel' and exists(with daily as(select movement_date d,sum(case when f.kind='استلام' then f.qty else -f.qty end) q from portfleet_v2.fuel f where f.owner_id=u and f.record_id<>aid group by movement_date),running as(select sum(daily.q) over(order by d) balance from daily) select 1 from running where balance<0) then raise exception 'FUEL_REVERSAL_NEGATIVE' using errcode='22023';end if;
  if kind='moves' then
   select * into strict pt from portfleet_v2.parts where owner_id=u and record_id=cmdvars.payload->>'part';
   newqty:=pt.qty+case when payload->>'kind'='صرف' then (payload->>'qty')::numeric else -(payload->>'qty')::numeric end;
   if newqty<0 then raise exception 'STOCK_REVERSAL_NEGATIVE' using errcode='22023';end if;
   update portfleet_v2.parts set qty=newqty,payload=jsonb_set(parts.payload,'{qty}',to_jsonb(newqty)) where owner_id=u and record_id=pt.record_id;
  end if;
  begin execute format('delete from portfleet_v2.%I where owner_id=$1 and record_id=$2',kind) using u,aid;
  exception when foreign_key_violation then raise exception 'RECORD_LINKED' using errcode='22023';end;
  insert into portfleet_v2.native_deleted(owner_id,operation_id,section,record_id,prior_payload,reason) values(u,op,kind,aid,payload,ref);

 elsif action='registry.import' then
  if (p-array['section','rows'])<>'{}'::jsonb or p->>'section' is null or p->>'section' not in ('assets','staff') or jsonb_typeof(p->'rows') is distinct from 'array' then raise exception 'INVALID_IMPORT' using errcode='22023';end if;
  if jsonb_array_length(p->'rows') not between 1 and 3000 then raise exception 'INVALID_IMPORT_COUNT' using errcode='22023';end if;
  batch_index:=0;
  for batch_row in select value from jsonb_array_elements(p->'rows') loop
   batch_index:=batch_index+1;
   if p->>'section'='assets' then
  perform portfleet_v2.native_fields(batch_row,array['id','code','type','model','plate','year','serial','department','notes','meter','status','safe','tank','ref']);
  aid:=rid||':'||batch_index::text;if batch_row?'id' then raise exception 'INVALID_ID' using errcode='22023';end if;
  ref:=portfleet_v2.native_text(batch_row,'code',128);kind:=portfleet_v2.native_text(batch_row,'type',40);label:=portfleet_v2.native_text(batch_row,'status',40);eid:=portfleet_v2.native_text(batch_row,'safe',4);
  perform portfleet_v2.native_text(batch_row,'model',500);m:=portfleet_v2.native_number(batch_row,'meter');q:=portfleet_v2.native_number(batch_row,'tank');x:=portfleet_v2.native_number(batch_row,'ref');
  if kind not in ('رافعة','آلية ثقيلة','سيارة خدمة','سيارة مخصصة') or label not in ('جاهزة','قيد التشغيل','صيانة','متوقفة') or eid not in ('نعم','لا') or (label in ('صيانة','متوقفة') and eid<>'لا') then raise exception 'INVALID_ASSET' using errcode='22023';end if;
  if coalesce(batch_row->>'year','')<>'' then
   if (batch_row->>'year') !~ '^[0-9]{4}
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
 then raise exception 'INVALID_YEAR' using errcode='22023';end if;
   if (batch_row->>'year')::int < 1900 or (batch_row->>'year')::int > extract(year from today)::int+1 then raise exception 'INVALID_YEAR' using errcode='22023';end if;
  end if;
  if exists(select 1 from portfleet_v2.assets t where t.owner_id=u and t.record_id<>aid and portfleet_v2.native_code(t.code)=portfleet_v2.native_code(ref)) then raise exception 'DUPLICATE_CODE' using errcode='22023';end if;
  payload:=(batch_row-'id')||jsonb_build_object('id',aid,'code',ref,'unit',case when kind like 'سيارة%' then 'كم' else 'ساعة' end);
  if label='قيد التشغيل' then raise exception 'INVALID_INITIAL_STATUS' using errcode='22023';end if;
  insert into portfleet_v2.assets values(u,aid,portfleet_v2.native_position(u,'assets'),payload,ref,kind,m,q,label,eid);

   else
  perform portfleet_v2.native_fields(batch_row,array['id','code','name','role','qual','expiry']);
  eid:=rid||':'||batch_index::text;if batch_row?'id' then raise exception 'INVALID_ID' using errcode='22023';end if;
  ref:=portfleet_v2.native_text(batch_row,'code',128);label:=portfleet_v2.native_text(batch_row,'name',500);kind:=portfleet_v2.native_text(batch_row,'role',40);aid:=portfleet_v2.native_text(batch_row,'qual',40);day:=portfleet_v2.native_date(batch_row,'expiry');
  if kind not in ('سائق','مشغل','فني') or aid not in ('رافعة','آلية ثقيلة','سيارة خدمة','سيارة مخصصة') then raise exception 'INVALID_STAFF' using errcode='22023';end if;
  if exists(select 1 from portfleet_v2.staff t where t.owner_id=u and t.record_id<>eid and portfleet_v2.native_code(t.code)=portfleet_v2.native_code(ref)) then raise exception 'DUPLICATE_CODE' using errcode='22023';end if;
  payload:=(batch_row-'id')||jsonb_build_object('id',eid,'code',ref,'name',label);
  insert into portfleet_v2.staff values(u,eid,portfleet_v2.native_position(u,'staff'),payload,ref,label,day);

   end if;
  end loop;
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

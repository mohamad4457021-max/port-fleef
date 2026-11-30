-- STAGED ONLY. Requires native-record-engine.staged.sql.
alter table portfleet_v2.native_workspace add column metadata jsonb not null default '{"version":1}'::jsonb
check(jsonb_typeof(metadata)='object' and metadata->'version'='1'::jsonb and not metadata ?| array['assets','staff','requests','assignments','cranes','fuel','work','plans','parts','moves','oils','audit']);
create function portfleet_v2.native_revision(p_owner uuid) returns bigint
language plpgsql set search_path to '' as $f$
declare r bigint;
begin
 select revision into r from portfleet_v2.native_workspace where owner_id=p_owner and enabled for share;
 if not found then raise exception 'NATIVE_NOT_ENABLED' using errcode='55000';end if;
 return r;
end $f$;

create function portfleet_v2.native_manifest(u uuid) returns jsonb
language plpgsql set search_path to '' as $f$
declare r bigint;k text;n bigint;counts jsonb:='{}';m jsonb;
begin
 r:=portfleet_v2.native_revision(u);
 select metadata into strict m from portfleet_v2.native_workspace where owner_id=u;
 foreach k in array array['assets','staff','requests','assignments','cranes','fuel','work','plans','parts','moves','oils','audit'] loop
 execute format('select count(*) from portfleet_v2.%I where owner_id=$1',k) into n using u;
 counts:=jsonb_set(counts,array[k],to_jsonb(n),true);
 end loop;
 return jsonb_build_object('revision',r,'mode','native','metadata',m,'counts',counts);
end $f$;

create function portfleet_v2.native_page(u uuid,p_revision bigint,p_section text,p_after bigint,p_limit int) returns jsonb
language plpgsql set search_path to '' as $f$
declare r bigint;rows jsonb;next_after bigint;
begin
 if p_revision is null or p_revision<1 or p_section is null or p_section not in ('assets','staff','requests','assignments','cranes','fuel','work','plans','parts','moves','oils','audit') or p_after is null or p_after<0 or p_limit is null or p_limit<1 or p_limit>250 then raise exception 'INVALID_PAGE' using errcode='22023';end if;
 r:=portfleet_v2.native_revision(u);
 if r<>p_revision then raise exception 'REVISION_CONFLICT' using errcode='40001';end if;
 execute format('select coalesce(jsonb_agg(payload order by source_position),''[]''::jsonb),max(source_position) from (select payload,source_position from portfleet_v2.%I where owner_id=$1 and source_position>$2 order by source_position limit $3) p',p_section) into rows,next_after using u,p_after,p_limit;
 return jsonb_build_object('revision',r,'section',p_section,'rows',rows,'next_after',next_after);
end $f$;

-- Historic audit rows remain unchanged. Native receipts provide a separate
-- immutable, paged activity journal; no whole-snapshot history is generated.
create function portfleet_v2.native_activity(u uuid,p_revision bigint,p_after bigint,p_limit int) returns jsonb
language plpgsql set search_path to '' as $f$
declare r bigint;rows jsonb;next_after bigint;
begin
 if p_revision is null or p_revision<1 or p_after is null or p_after<0 or p_limit is null or p_limit<1 or p_limit>250 then raise exception 'INVALID_PAGE' using errcode='22023';end if;
 r:=portfleet_v2.native_revision(u);if r<>p_revision then raise exception 'REVISION_CONFLICT' using errcode='40001';end if;
 select coalesce(jsonb_agg(to_jsonb(t) order by t.resulting_revision),'[]'),max(t.resulting_revision) into rows,next_after
 from (select operation_id,actor_id,expected_revision,resulting_revision,action,arguments,recorded_at from portfleet_v2.native_receipt where owner_id=u and resulting_revision>p_after order by resulting_revision limit p_limit) t;
 return jsonb_build_object('revision',r,'rows',rows,'next_after',next_after);
end $f$;

CREATE OR REPLACE FUNCTION portfleet_v2.native_cost_report(p_owner uuid, p_from date DEFAULT NULL::date, p_to date DEFAULT NULL::date)
 RETURNS TABLE(source_revision bigint, asset_id text, asset_code text, asset_type text, fuel_litres numeric, unpriced_fuel_litres numeric, priced_fuel_cost numeric, parts_cost numeric, work_cost numeric, oil_cost numeric, recorded_cost_subtotal numeric, all_fuel_priced boolean)
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare rev bigint;
begin
 if (p_from is not null and not isfinite(p_from)) or (p_to is not null and not isfinite(p_to)) or (p_from is not null and p_to is not null and p_from>p_to) then
 raise exception 'INVALID_REPORT_RANGE' using errcode='22023';end if;
 rev:=portfleet_v2.native_revision(p_owner);
 return query
 with f as (
 select x.asset_id,sum(x.qty) litres,
 sum(case when jsonb_typeof(x.payload->'unitCost')='number' then 0 else x.qty end) unpriced,
 sum(case when jsonb_typeof(x.payload->'unitCost')='number' then x.qty*(x.payload->>'unitCost')::numeric else 0 end) priced
 from portfleet_v2.fuel x where x.owner_id=p_owner and x.kind='صرف'
 and (p_from is null or x.movement_date>=p_from) and (p_to is null or x.movement_date<=p_to) group by x.asset_id
 ), m as (
 select w.asset_id,sum(x.qty*x.unit_cost) amount from portfleet_v2.moves x
 join portfleet_v2.work w on w.owner_id=x.owner_id and w.record_id=x.work_id
 where x.owner_id=p_owner and x.kind='صرف'
 and (p_from is null or x.movement_date>=p_from) and (p_to is null or x.movement_date<=p_to) group by w.asset_id
 ), w as (
 select x.asset_id,sum(x.cost) amount from portfleet_v2.work x where x.owner_id=p_owner
 and (p_from is null or x.work_date>=p_from) and (p_to is null or x.work_date<=p_to) group by x.asset_id
 ), o as (
 select x.asset_id,sum(x.cost) amount from portfleet_v2.oils x where x.owner_id=p_owner
 and (p_from is null or x.changed_on>=p_from) and (p_to is null or x.changed_on<=p_to) group by x.asset_id
 )
 select rev,a.record_id,a.code,a.kind,coalesce(f.litres,0),coalesce(f.unpriced,0),coalesce(f.priced,0),
 coalesce(m.amount,0),coalesce(w.amount,0),coalesce(o.amount,0),
 coalesce(f.priced,0)+coalesce(m.amount,0)+coalesce(w.amount,0)+coalesce(o.amount,0),
 coalesce(f.unpriced,0)=0
 from portfleet_v2.assets a left join f on f.asset_id=a.record_id left join m on m.asset_id=a.record_id
 left join w on w.asset_id=a.record_id left join o on o.asset_id=a.record_id
 where a.owner_id=p_owner order by a.code;
end $function$;

CREATE OR REPLACE FUNCTION portfleet_v2.native_oil_schedule(p_owner uuid, p_day date DEFAULT ((now() AT TIME ZONE 'Asia/Damascus'::text))::date)
 RETURNS TABLE(source_revision bigint, asset_id text, asset_code text, oil_type text, last_change date, last_meter numeric, current_meter numeric, next_meter numeric, next_date date, remaining_units numeric, service_state text)
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare rev bigint;
begin
 if p_day is null or not isfinite(p_day) then raise exception 'INVALID_REPORT_DATE' using errcode='22023';end if;
 rev:=portfleet_v2.native_revision(p_owner);
 return query
 with latest as (
 select distinct on (o.asset_id,o.oil_type) o.asset_id,o.oil_type,o.changed_on,o.meter,o.interval_units,
 nullif(o.payload->>'nextDate','')::date as due
 from portfleet_v2.oils o where o.owner_id=p_owner
 order by o.asset_id,o.oil_type,o.changed_on desc,o.meter desc,o.source_position desc
 ), calc as (
 select l.*,a.code,a.meter as actual,l.meter+l.interval_units-a.meter as left_units
 from latest l join portfleet_v2.assets a on a.owner_id=p_owner and a.record_id=l.asset_id
 )
 select rev,c.asset_id,c.code,c.oil_type,c.changed_on,c.meter,c.actual,c.meter+c.interval_units,c.due,c.left_units,
 case when c.left_units<=0 or c.due<=p_day then 'مستحق'
 when c.left_units<=c.interval_units*0.1 or c.due<=p_day+30 then 'قريب' else 'ضمن الموعد' end
 from calc c order by c.code,c.oil_type;
end $function$;

CREATE OR REPLACE FUNCTION portfleet_v2.native_dashboard_report(p_owner uuid, p_period text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare r bigint; d date:=(now() at time zone 'Asia/Damascus')::date; f date; result jsonb;
begin
 if p_period is null or p_period not in ('today','month','all') then raise exception 'INVALID_REPORT_PERIOD' using errcode='22023';end if;
 r:=portfleet_v2.native_revision(p_owner);
 f:=case p_period when 'today' then d when 'month' then date_trunc('month',d::timestamp)::date else null end;
 select jsonb_build_object(
 'revision',r::text,'period',p_period,'from',f,'through',d,
 'assets',(select jsonb_build_object('total',count(*),'ready',count(*) filter(where status='جاهزة' and safe='نعم'),'running',count(*) filter(where status='قيد التشغيل'),'maintenance',count(*) filter(where status='صيانة'),'stopped',count(*) filter(where status='متوقفة')) from portfleet_v2.assets where owner_id=p_owner),
 'requests',(select jsonb_build_object('pending',count(*) filter(where status='معلق'),'active',count(*) filter(where status='منطلق')) from portfleet_v2.requests where owner_id=p_owner),
 'work',(select jsonb_build_object('open',count(*) filter(where status<>'مغلق')) from portfleet_v2.work where owner_id=p_owner),
 'parts',(select jsonb_build_object('low_stock',count(*) filter(where qty<=min_qty),'stock_value',coalesce(sum(qty*unit_cost),0)) from portfleet_v2.parts where owner_id=p_owner),
 'fuel_balance',(select coalesce(sum(case when kind='استلام' then qty else -qty end),0) from portfleet_v2.fuel where owner_id=p_owner),
 'oil',(select jsonb_build_object('due',count(*) filter(where service_state='مستحق'),'near',count(*) filter(where service_state='قريب')) from portfleet_v2.native_oil_schedule(p_owner,d)),
 'cranes',(select jsonb_build_object('shifts',count(*),'tonnes',coalesce(sum(tonnes),0),'work_hours',coalesce(sum(work_hours),0),'downtime_hours',coalesce(sum(down_hours),0)) from portfleet_v2.cranes where owner_id=p_owner and (f is null or shift_date>=f) and shift_date<=d),
 'cost',(select jsonb_build_object('fuel_litres',coalesce(sum(fuel_litres),0),'unpriced_fuel_litres',coalesce(sum(unpriced_fuel_litres),0),'priced_fuel_cost',coalesce(sum(priced_fuel_cost),0),'parts_cost',coalesce(sum(parts_cost),0),'work_cost',coalesce(sum(work_cost),0),'oil_cost',coalesce(sum(oil_cost),0),'recorded_subtotal',coalesce(sum(recorded_cost_subtotal),0)) from portfleet_v2.native_cost_report(p_owner,f,d))
 ) into result;
 return result;
end $function$;

CREATE OR REPLACE FUNCTION portfleet_v2.require_current_projection(p_owner uuid)
 RETURNS bigint
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare r bigint;
begin
 if exists(select 1 from portfleet_v2.native_workspace where owner_id=p_owner and enabled) then raise exception 'NATIVE_READ_REQUIRED' using errcode='55000';end if;
 select revision into r from public.portfleet_state where owner_id=p_owner for share;
 if r is null or not exists(select 1 from portfleet_v2.projection_status p where p.owner_id=p_owner
 and p.state='ready' and p.source_revision=r and p.projected_revision=r)
 or not exists(select 1 from portfleet_v2.workspace w where w.owner_id=p_owner and w.source_revision=r)
 then raise exception 'REPORT_PROJECTION_NOT_READY' using errcode='40001';end if;
 return r;
end $function$;
create function public.portfleet_native_manifest() returns jsonb language plpgsql security definer set search_path to '' as $f$
begin
 if not portfleet_guard.owner_active() then raise exception 'OWNER_REQUIRED' using errcode='42501';end if;
 return portfleet_v2.native_manifest(auth.uid());
end $f$;
revoke all on function public.portfleet_native_manifest() from public,anon,authenticated;
create function public.portfleet_native_page(p_revision bigint,p_section text,p_after bigint,p_limit int) returns jsonb language plpgsql security definer set search_path to '' as $f$
begin
 if not portfleet_guard.owner_active() then raise exception 'OWNER_REQUIRED' using errcode='42501';end if;
 return portfleet_v2.native_page(auth.uid(),p_revision,p_section,p_after,p_limit);
end $f$;
revoke all on function public.portfleet_native_page(bigint,text,bigint,int) from public,anon,authenticated;
create function public.portfleet_native_activity(p_revision bigint,p_after bigint,p_limit int) returns jsonb language plpgsql security definer set search_path to '' as $f$
begin
 if not portfleet_guard.owner_active() then raise exception 'OWNER_REQUIRED' using errcode='42501';end if;
 return portfleet_v2.native_activity(auth.uid(),p_revision,p_after,p_limit);
end $f$;
revoke all on function public.portfleet_native_activity(bigint,bigint,int) from public,anon,authenticated;
create function public.portfleet_native_dashboard_report(p_period text) returns jsonb language plpgsql security definer set search_path to '' as $f$
begin
 if not portfleet_guard.owner_active() then raise exception 'OWNER_REQUIRED' using errcode='42501';end if;
 return portfleet_v2.native_dashboard_report(auth.uid(),p_period);
end $f$;
revoke all on function public.portfleet_native_dashboard_report(text) from public,anon,authenticated;
revoke all on function portfleet_v2.native_revision(uuid),portfleet_v2.native_manifest(uuid),portfleet_v2.native_page(uuid,bigint,text,bigint,int),portfleet_v2.native_activity(uuid,bigint,bigint,int),portfleet_v2.native_dashboard_report(uuid,text),portfleet_v2.native_cost_report(uuid,date,date),portfleet_v2.native_oil_schedule(uuid,date) from public,anon,authenticated;

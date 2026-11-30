-- Owner dashboard report. Single revision, current-state counters plus
-- date-bounded activity. No personal or staff data exposure, no new writes.
begin;
create function portfleet_v2.dashboard_report(p_owner uuid,p_period text)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare r bigint; d date:=(now() at time zone 'Asia/Damascus')::date; f date; result jsonb;
begin
 if p_period is null or p_period not in ('today','month','all') then raise exception 'INVALID_REPORT_PERIOD' using errcode='22023';end if;
 r:=portfleet_v2.require_current_projection(p_owner);
 f:=case p_period when 'today' then d when 'month' then date_trunc('month',d::timestamp)::date else null end;
 select jsonb_build_object(
 'revision',r::text,'period',p_period,'from',f,'through',d,
 'assets',(select jsonb_build_object('total',count(*),'ready',count(*) filter(where status='جاهزة' and safe='نعم'),'running',count(*) filter(where status='قيد التشغيل'),'maintenance',count(*) filter(where status='صيانة'),'stopped',count(*) filter(where status='متوقفة')) from portfleet_v2.assets where owner_id=p_owner),
 'requests',(select jsonb_build_object('pending',count(*) filter(where status='معلق'),'active',count(*) filter(where status='منطلق')) from portfleet_v2.requests where owner_id=p_owner),
 'work',(select jsonb_build_object('open',count(*) filter(where status<>'مغلق')) from portfleet_v2.work where owner_id=p_owner),
 'parts',(select jsonb_build_object('low_stock',count(*) filter(where qty<=min_qty),'stock_value',coalesce(sum(qty*unit_cost),0)) from portfleet_v2.parts where owner_id=p_owner),
 'fuel_balance',(select coalesce(sum(case when kind='استلام' then qty else -qty end),0) from portfleet_v2.fuel where owner_id=p_owner),
 'oil',(select jsonb_build_object('due',count(*) filter(where service_state='مستحق'),'near',count(*) filter(where service_state='قريب')) from portfleet_v2.oil_service_schedule(p_owner,d)),
 'cranes',(select jsonb_build_object('shifts',count(*),'tonnes',coalesce(sum(tonnes),0),'work_hours',coalesce(sum(work_hours),0),'downtime_hours',coalesce(sum(down_hours),0)) from portfleet_v2.cranes where owner_id=p_owner and (f is null or shift_date>=f) and shift_date<=d),
 'cost',(select jsonb_build_object('fuel_litres',coalesce(sum(fuel_litres),0),'unpriced_fuel_litres',coalesce(sum(unpriced_fuel_litres),0),'priced_fuel_cost',coalesce(sum(priced_fuel_cost),0),'parts_cost',coalesce(sum(parts_cost),0),'work_cost',coalesce(sum(work_cost),0),'oil_cost',coalesce(sum(oil_cost),0),'recorded_subtotal',coalesce(sum(recorded_cost_subtotal),0)) from portfleet_v2.asset_direct_cost_report(p_owner,f,d))
 ) into result;
 return result;
end $$;
revoke all on function portfleet_v2.dashboard_report(uuid,text) from public,anon,authenticated;
-- Existing public RPC pattern: owner identity comes only from auth.uid().
-- No arbitrary tenant parameter and no direct client access to V2.
create function public.portfleet_dashboard_report(p_period text default 'month')
returns jsonb language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid();
begin
 if u is null or not exists(select 1 from public.portfleet_owner o join auth.users a on a.id=o.user_id where o.user_id=u and a.email_confirmed_at is not null) then
 raise exception 'OWNER_REQUIRED' using errcode='42501';end if;
 return portfleet_v2.dashboard_report(u,p_period);
end $$;
revoke all on function public.portfleet_dashboard_report(text) from public,anon,authenticated;
grant execute on function public.portfleet_dashboard_report(text) to authenticated;
notify pgrst,'reload schema';
commit;

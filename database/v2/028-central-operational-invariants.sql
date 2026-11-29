-- Cross-module central rules, V1 authoritative, V2 atomic projection.
-- Validate final state so a legitimate offline batch may contain several transitions.
begin;
set local lock_timeout='5s';
lock table public.portfleet_state in share row exclusive mode;
create function portfleet_guard.central_operations_after_write()
returns trigger language plpgsql security invoker set search_path='' as $$
declare u uuid:=new.owner_id; prior jsonb:='{}'::jsonb;
 d date:=(now() at time zone 'Asia/Damascus')::date;
begin
 if tg_op='UPDATE' then prior:=old.snapshot;end if;
 -- One open repair per asset; an asset in repair cannot simultaneously be dispatched.
 if exists(select 1 from portfleet_v2.work w where w.owner_id=u and w.status<>'مغلق' group by w.asset_id having count(*)>1)
 or exists(select 1 from portfleet_v2.work w join portfleet_v2.assets a on a.owner_id=w.owner_id and a.record_id=w.asset_id
 where w.owner_id=u and w.status<>'مغلق' and (a.status<>'صيانة' or a.safe<>'لا'))
 then raise exception 'CENTRAL_OPEN_WORK_CONFLICT' using errcode='22023';end if;
 -- Active and approved requests require the proper vehicle and driver identity.
 -- Existing reservations may remain pending dispatch while a vehicle is in repair.
 if exists(select 1 from portfleet_v2.requests r
 left join portfleet_v2.assets a on a.owner_id=r.owner_id and a.record_id=r.asset_id
 left join portfleet_v2.staff e on e.owner_id=r.owner_id and e.record_id=r.driver_id
 where r.owner_id=u and r.status in ('معتمد','منطلق') and
 (a.kind is distinct from 'سيارة خدمة' or e.record_id is null))
 then raise exception 'CENTRAL_REQUEST_RESOURCE_INVALID' using errcode='22023';end if;
 -- Check qualifications when a reservation is newly approved or dispatched.
 if exists(select 1 from portfleet_v2.requests r join portfleet_v2.staff e on e.owner_id=r.owner_id and e.record_id=r.driver_id
 where r.owner_id=u and r.status in ('معتمد','منطلق')
 and not exists(select 1 from jsonb_array_elements(coalesce(prior->'requests','[]'::jsonb)) o(v)
 where o.v->>'id'=r.record_id and o.v->>'status'=r.status and o.v->>'asset'=r.asset_id and o.v->>'driver'=r.driver_id)
 and (e.payload->>'role' is distinct from 'سائق' or e.payload->>'qual' is distinct from 'سيارة خدمة'
 or e.expiry is null or e.expiry<least(d,r.start_at::date)))
 then raise exception 'CENTRAL_DRIVER_QUALIFICATION_INVALID' using errcode='22023';end if;
 -- Scheduled intervals must not overlap; only one actual dispatch per vehicle/driver.
 if exists(select 1 from portfleet_v2.requests r join portfleet_v2.requests q on q.owner_id=r.owner_id and q.record_id>r.record_id
 where r.owner_id=u and r.status in ('معتمد','منطلق') and q.status in ('معتمد','منطلق')
 and (r.asset_id=q.asset_id or r.driver_id=q.driver_id)
 and ((r.status='منطلق' and q.status='منطلق') or (r.start_at<q.end_at and q.start_at<r.end_at)))
 then raise exception 'CENTRAL_BOOKING_CONFLICT' using errcode='22023';end if;
 if exists(select 1 from portfleet_v2.requests r join portfleet_v2.assets a on a.owner_id=r.owner_id and a.record_id=r.asset_id
 where r.owner_id=u and r.status='منطلق' and
 (a.status<>'قيد التشغيل' or exists(select 1 from portfleet_v2.work w where w.owner_id=u and w.asset_id=r.asset_id and w.status<>'مغلق')))
 then raise exception 'CENTRAL_DISPATCH_CONFLICT' using errcode='22023';end if;
 -- No regression or disappearance of a dispatched request; allow forward offline batches.
 if exists(select 1 from jsonb_array_elements(coalesce(prior->'requests','[]'::jsonb)) o(v)
 left join portfleet_v2.requests r on r.owner_id=u and r.record_id=o.v->>'id'
 where (o.v->>'status'='منطلق' and (r.record_id is null or r.status not in ('منطلق','مغلق') or r.asset_id is distinct from o.v->>'asset' or r.driver_id is distinct from o.v->>'driver'))
 or (o.v->>'status' in ('مغلق','مرفوض') and r.record_id is not null and r.status is distinct from o.v->>'status')
 or (o.v->>'status'='معتمد' and r.status='معلق'))
 then raise exception 'CENTRAL_REQUEST_TRANSITION_INVALID' using errcode='22023';end if;
 -- Check actual trip readings, including return reading and final asset reading.
 if exists(select 1 from portfleet_v2.requests r left join portfleet_v2.assets a on a.owner_id=r.owner_id and a.record_id=r.asset_id
 where r.owner_id=u and r.status in ('منطلق','مغلق')
 and (a.kind is distinct from 'سيارة خدمة'
 or jsonb_typeof(r.payload->'startMeter') is distinct from 'number'
 or (r.payload->>'startMeter')::numeric<0
 or (r.payload->>'startMeter')::numeric>a.meter
 or (r.status='مغلق' and (jsonb_typeof(r.payload->'endMeter') is distinct from 'number'
 or (r.payload->>'endMeter')::numeric<(r.payload->>'startMeter')::numeric
 or (r.payload->>'endMeter')::numeric>a.meter))))
 then raise exception 'CENTRAL_TRIP_METER_INVALID' using errcode='22023';end if;
 -- New crane shifts: actual shift date/qualification and bounded hours.
 if exists(select 1 from portfleet_v2.cranes c join portfleet_v2.assets a on a.owner_id=c.owner_id and a.record_id=c.asset_id
 join portfleet_v2.staff e on e.owner_id=c.owner_id and e.record_id=c.operator_id
 where c.owner_id=u and not exists(select 1 from jsonb_array_elements(coalesce(prior->'cranes','[]'::jsonb)) o(v) where o.v->>'id'=c.record_id)
 and (a.kind<>'رافعة' or e.payload->>'role' is distinct from 'مشغل' or e.payload->>'qual' is distinct from 'رافعة'
 or e.expiry is null or e.expiry<c.shift_date or not isfinite(c.shift_date) or c.shift_date>d
 or c.shift not in ('أ','ب','ج') or c.work_hours+c.wait_hours+c.down_hours>12
 or (c.work_hours=0 and c.tonnes<>0)))
 then raise exception 'CENTRAL_CRANE_SHIFT_INVALID' using errcode='22023';end if;
 -- Allocations: dedicated vehicle, valid dates; no overlapping actual intervals.
 if exists(select 1 from portfleet_v2.assignments r join portfleet_v2.assets a on a.owner_id=r.owner_id and a.record_id=r.asset_id
 where r.owner_id=u and (a.kind<>'سيارة مخصصة' or not isfinite(r.assigned_on) or r.assigned_on>d or (r.returned_on is not null and (not isfinite(r.returned_on) or r.returned_on>d))))
 or exists(select 1 from portfleet_v2.assignments r join portfleet_v2.assignments q on q.owner_id=r.owner_id and q.asset_id=r.asset_id and q.record_id>r.record_id
 where r.owner_id=u and (r.returned_on is null or q.assigned_on<r.returned_on) and (q.returned_on is null or r.assigned_on<q.returned_on)
 and (r.returned_on is null or r.returned_on>r.assigned_on) and (q.returned_on is null or q.returned_on>q.assigned_on))
 then raise exception 'CENTRAL_ASSIGNMENT_CONFLICT' using errcode='22023';end if;
 return new;
end $$;
revoke all on function portfleet_guard.central_operations_after_write() from public,anon,authenticated;
create trigger portfleet_zy_central_operations after insert or update of snapshot,revision on public.portfleet_state for each row execute function portfleet_guard.central_operations_after_write();
commit;

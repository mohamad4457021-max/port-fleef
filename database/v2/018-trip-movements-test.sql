-- CI synthetic fixture extension only. Roll back all changes.
begin;
update public.portfleet_state set snapshot=jsonb_set(jsonb_set(jsonb_set(snapshot,
 '{assets}',snapshot->'assets'||'[
 {"id":"ci-car","code":"CI-CAR","type":"سيارة خدمة","meter":0,"tank":60,"status":"جاهزة","safe":"نعم"},
 {"id":"ci-crane","code":"CI-CRANE","type":"رافعة","meter":0,"tank":100,"status":"جاهزة","safe":"نعم"}]'::jsonb),
 '{staff}',snapshot->'staff'||'[
 {"id":"ci-driver","code":"CI-DRIVER","name":"CI Driver","role":"سائق","qual":"سيارة خدمة","expiry":"2099-01-01"},
 {"id":"ci-operator","code":"CI-OP","name":"CI Operator","role":"مشغل","qual":"رافعة","expiry":"2099-01-01"}]'::jsonb),
 '{requests}',snapshot->'requests'||'[
 {"id":"ci-r1","status":"معلق","start":"2026-01-02T08:00","end":"2026-01-02T10:00"},
 {"id":"ci-r2","status":"معلق","start":"2026-01-02T09:00","end":"2026-01-02T11:00"}]'::jsonb)
where owner_id='00000000-0000-4000-8000-000000000001';
select portfleet_v2.stage_owner('00000000-0000-4000-8000-000000000001',1);
insert into portfleet_v2.api_workspace values ('00000000-0000-4000-8000-000000000001',true);
set local role authenticated;
do $$
declare o uuid:='00000000-0000-4000-8000-000000000001';
 a uuid:='a0000000-0000-4000-8000-000000000001';
 d uuid:='a0000000-0000-4000-8000-000000000002';
 r uuid:='a0000000-0000-4000-8000-000000000003';
 b uuid:='a0000000-0000-4000-8000-000000000004';
 n bigint;
begin
 perform set_config('request.jwt.claim.sub',o::text,true);
 perform portfleet_v2_api.decide_request(o,a,'ci-r1','معلق','معتمد','ci-car','ci-driver');
 if portfleet_v2_api.move_trip(o,d,'ci-r1','dispatch',100)<>1 then raise exception 'BAD_DISPATCH';end if;
 if portfleet_v2_api.move_trip(o,d,'ci-r1','dispatch',100)<>1 then raise exception 'BAD_RETRY';end if;
 begin
  perform portfleet_v2_api.decide_request(o,b,'ci-r2','معلق','معتمد','ci-car','ci-driver');
  raise exception 'EXPECTED_ACTIVE_CONFLICT';
 exception when invalid_parameter_value then if sqlerrm<>'REQUEST_BOOKING_CONFLICT' then raise;end if;end;
 begin
  perform portfleet_v2_api.move_trip(o,r,'ci-r1','return',99);
  raise exception 'EXPECTED_METER_DENIAL';
 exception when invalid_parameter_value then if sqlerrm<>'METER_REGRESSION' then raise;end if;end;
 if portfleet_v2_api.move_trip(o,r,'ci-r1','return',150)<>2 then raise exception 'BAD_RETURN';end if;
 perform portfleet_v2_api.decide_request(o,b,'ci-r2','معلق','معتمد','ci-car','ci-driver');
 begin
  perform portfleet_v2_api.move_trip(o,'a0000000-0000-4000-8000-000000000005','ci-r2','dispatch',149);
  raise exception 'EXPECTED_PREVIOUS_TRIP_METER_DENIAL';
 exception when invalid_parameter_value then if sqlerrm<>'METER_REGRESSION' then raise;end if;end;
 select count(*) into n from portfleet_v2_api.audit_page(o) as audit_row(entry) where audit_row.entry->>'action'='trip.move';
 if n<>2 then raise exception 'BAD_TRIP_AUDIT';end if;
end $$;
reset role;
do $$
declare o uuid:='00000000-0000-4000-8000-000000000001';
begin
 if (select status from portfleet_v2.effective_requests(o) where request_id='ci-r1') is distinct from 'مغلق' then raise exception 'BAD_TRIP_PROJECTION';end if;
 if (select count(*) from portfleet_v2.verify_owner(o) where exact_match)<>12 then raise exception 'BASELINE_CHANGED';end if;
 if has_function_privilege('anon','portfleet_v2_api.move_trip(uuid,uuid,text,text,numeric)','EXECUTE') then raise exception 'ANON_EXECUTE';end if;
 raise notice 'PASS: trip dispatch/return, active booking guard, monotonic meter, exact retry and audit';
end $$;
rollback;

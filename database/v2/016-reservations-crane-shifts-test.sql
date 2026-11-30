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
 u uuid:='00000000-0000-4000-8000-000000000002';
 op1 uuid:='90000000-0000-4000-8000-000000000001';
 op2 uuid:='90000000-0000-4000-8000-000000000002';
 op3 uuid:='90000000-0000-4000-8000-000000000003';
 op4 uuid:='90000000-0000-4000-8000-000000000004';
 op5 uuid:='90000000-0000-4000-8000-000000000005';
 n bigint;
begin
 perform set_config('request.jwt.claim.sub',u::text,true);
 begin
  perform portfleet_v2_api.decide_request(o,op1,'ci-r1','معلق','معتمد','ci-car','ci-driver');
  raise exception 'EXPECTED_DENIAL';
 exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',o::text,true);
 if portfleet_v2_api.decide_request(o,op1,'ci-r1','معلق','معتمد','ci-car','ci-driver')<>1 then raise exception 'BAD_APPROVAL';end if;
 if portfleet_v2_api.decide_request(o,op1,'ci-r1','معلق','معتمد','ci-car','ci-driver')<>1 then raise exception 'BAD_RETRY';end if;
 begin
  perform portfleet_v2_api.decide_request(o,op2,'ci-r2','معلق','معتمد','ci-car','ci-driver');
  raise exception 'EXPECTED_OVERLAP_DENIAL';
 exception when invalid_parameter_value then if sqlerrm<>'REQUEST_BOOKING_CONFLICT' then raise;end if;end;
 if portfleet_v2_api.decide_request(o,op2,'ci-r1','معتمد','مرفوض',null,null)<>2 then raise exception 'BAD_REJECTION';end if;
 if portfleet_v2_api.decide_request(o,op3,'ci-r2','معلق','معتمد','ci-car','ci-driver')<>3 then raise exception 'BOOKING_NOT_RELEASED';end if;
 begin
  perform portfleet_v2_api.register_crane(o,op4,'ci-crane','ci-operator','2026-01-02','أ',8,5,0,10,5);
  raise exception 'EXPECTED_HOURS_DENIAL';
 exception when invalid_parameter_value then if sqlerrm<>'INVALID_CRANE_SHIFT' then raise;end if;end;
 begin
  perform portfleet_v2_api.register_crane(o,op4,'ci-crane','ci-driver','2026-01-02','أ',6,1,0,10,5);
  raise exception 'EXPECTED_OPERATOR_DENIAL';
 exception when invalid_parameter_value then if sqlerrm<>'OPERATOR_NOT_QUALIFIED' then raise;end if;end;
 if portfleet_v2_api.register_crane(o,op4,'ci-crane','ci-operator','2026-01-02','أ',6,1,0,10,5)<>1 then raise exception 'BAD_SHIFT';end if;
 if portfleet_v2_api.register_crane(o,op4,'ci-crane','ci-operator','2026-01-02','أ',6,1,0,10,5)<>1 then raise exception 'BAD_SHIFT_RETRY';end if;
 begin
  perform portfleet_v2_api.register_crane(o,op5,'ci-crane','ci-operator','2026-01-02','أ',6,1,0,10,5);
  raise exception 'EXPECTED_DUPLICATE_SHIFT';
 exception when invalid_parameter_value then if sqlerrm<>'CRANE_SHIFT_CONFLICT' then raise;end if;end;
 select count(*) into n from portfleet_v2_api.audit_page(o) a where a->>'action' in ('request.decide','crane.register');
 if n<>4 then raise exception 'BAD_AUDIT_COUNT: %',n;end if;
end $$;
reset role;
do $$
declare o uuid:='00000000-0000-4000-8000-000000000001';
begin
 if (select status from portfleet_v2.effective_requests(o) where request_id='ci-r1') is distinct from 'مرفوض' then raise exception 'BAD_EFFECTIVE_REJECTION';end if;
 if (select status from portfleet_v2.effective_requests(o) where request_id='ci-r2') is distinct from 'معتمد' then raise exception 'BAD_EFFECTIVE_APPROVAL';end if;
 if (select count(*) from portfleet_v2.verify_owner(o) where exact_match)<>12 then raise exception 'BASELINE_CHANGED';end if;
 if has_function_privilege('anon','portfleet_v2_api.decide_request(uuid,uuid,text,text,text,text,text)','EXECUTE')
 or has_function_privilege('anon','portfleet_v2_api.register_crane(uuid,uuid,text,text,date,text,numeric,numeric,numeric,numeric,numeric)','EXECUTE') then raise exception 'ANONYMOUS_EXECUTE';end if;
 raise notice 'PASS: reservation overlap, rejection release, crane hours, operator qualification, exact retry and audit';
end $$;
rollback;

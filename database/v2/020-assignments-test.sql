-- CI only. Rollback all synthetic data.
begin;
select portfleet_v2.stage_owner('00000000-0000-4000-8000-000000000001',1);
insert into portfleet_v2.api_workspace values ('00000000-0000-4000-8000-000000000001',true);
set local role authenticated;
do $$
declare o uuid:='00000000-0000-4000-8000-000000000001';
 a uuid:='b0000000-0000-4000-8000-000000000001';
 e uuid:='b0000000-0000-4000-8000-000000000002';
 f uuid:='b0000000-0000-4000-8000-000000000003';
 n bigint;
begin
 perform set_config('request.jwt.claim.sub',o::text,true);
 begin
  perform portfleet_v2_api.create_assignment(o,a,'c','CI','CI-1','2026-01-02',100);
  raise exception 'EXPECTED_ACTIVE_ASSIGNMENT_DENIAL';
 exception when invalid_parameter_value then if sqlerrm<>'ASSIGNMENT_OVERLAP' then raise;end if;end;
 begin
  perform portfleet_v2_api.end_assignment(o,e,'as','2025-12-31');
  raise exception 'EXPECTED_DATE_DENIAL';
 exception when invalid_parameter_value then if sqlerrm<>'RETURN_BEFORE_ASSIGNMENT' then raise;end if;end;
 if portfleet_v2_api.end_assignment(o,e,'as','2026-01-02')<>1 then raise exception 'BAD_END';end if;
 if portfleet_v2_api.end_assignment(o,e,'as','2026-01-02')<>1 then raise exception 'BAD_END_RETRY';end if;
 if portfleet_v2_api.create_assignment(o,a,'c','CI','CI-1','2026-01-03',100)<>1 then raise exception 'BAD_ASSIGNMENT';end if;
 if portfleet_v2_api.create_assignment(o,a,'c','CI','CI-1','2026-01-03',100)<>1 then raise exception 'BAD_CREATE_RETRY';end if;
 if portfleet_v2_api.end_assignment(o,f,a::text,'2026-01-04')<>2 then raise exception 'BAD_NEW_ASSIGNMENT_END';end if;
 select count(*) into n from portfleet_v2_api.audit_page(o) x where x->>'action' in ('assignment.create','assignment.end');
 if n<>3 then raise exception 'BAD_ASSIGNMENT_AUDIT';end if;
end $$;
reset role;
do $$
declare o uuid:='00000000-0000-4000-8000-000000000001';
begin
 if (select count(*) from portfleet_v2.effective_assignments(o) where returned_on is null)<>0 then raise exception 'ACTIVE_ASSIGNMENT_REMAINED';end if;
 if (select count(*) from portfleet_v2.verify_owner(o) where exact_match)<>12 then raise exception 'BASELINE_CHANGED';end if;
 if has_function_privilege('anon','portfleet_v2_api.create_assignment(uuid,uuid,text,text,text,date,numeric)','EXECUTE')
 or has_function_privilege('anon','portfleet_v2_api.end_assignment(uuid,uuid,text,date)','EXECUTE') then raise exception 'ANON_EXECUTE';end if;
 raise notice 'PASS: dedicated vehicle allocation, overlap, return dates, retries and audit';
end $$;
rollback;

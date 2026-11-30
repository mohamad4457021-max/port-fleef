-- Rollback-only rehearsal. No actual login credentials or persistent test accounts.
do $test$
declare u uuid; rev bigint; s jsonb; fixture jsonb; employee uuid:=gen_random_uuid(); outsider uuid:=gen_random_uuid(); unconfirmed uuid:=gen_random_uuid(); id1 uuid:=gen_random_uuid(); id2 uuid:=gen_random_uuid(); j jsonb; r bigint; day date:=(now() at time zone 'Asia/Damascus')::date; st text; en text; personal jsonb;
begin
 select owner_id,revision,snapshot into strict u,rev,s from public.portfleet_state;
 if portfleet_v2.write_authority(u)<>'v1' or jsonb_array_length(s->'assets')<>0 or exists(select 1 from public.portfleet_staff_access) then raise exception 'STAFF_REHEARSAL_PRECONDITIONS';end if;
 st:=day::text||'T08:00';en:=day::text||'T10:00';
 fixture:=jsonb_set(s,'{assets}','[{"id":"staff-test-car","code":"STAFF-TEST","type":"سيارة خدمة","meter":0,"tank":60,"status":"جاهزة","safe":"نعم"}]'::jsonb);
 select jsonb_object_agg(k,case when k='version' then v else '[]'::jsonb end) into personal from jsonb_each(s) t(k,v);
 begin
 insert into auth.users(id,aud,role,email,email_confirmed_at,created_at,updated_at) values
 (employee,'authenticated','authenticated',employee::text||'@example.invalid',now(),now(),now()),
 (outsider,'authenticated','authenticated',outsider::text||'@example.invalid',now(),now(),now()),
 (unconfirmed,'authenticated','authenticated',unconfirmed::text||'@example.invalid',null,now(),now());
 perform set_config('request.jwt.claim.sub',u::text,true);
 perform set_config('request.jwt.claims',jsonb_build_object('sub',u,'role','authenticated')::text,true);
 execute 'set local role authenticated';
 if public.portfleet_save(rev,fixture)<>rev+1 then raise exception 'FIXTURE_SAVE_FAILED';end if;
 if public.portfleet_staff_update_v811(employee,0,true,array['requests','fuel'],'Test','Test','Test','T1',array['requests'],true)<>1 then raise exception 'GRANT_FAILED';end if;
 begin perform public.portfleet_staff_update_v811(unconfirmed,0,true,array['requests'],'Test','Test','Test','T2',array['requests'],true);
 raise exception 'UNCONFIRMED_GRANT_ALLOWED';exception when invalid_parameter_value then if sqlerrm<>'EMAIL_CONFIRMATION_REQUIRED' then raise;end if;end;
 execute 'reset role';
 perform set_config('request.jwt.claim.sub',employee::text,true);
 perform set_config('request.jwt.claims',jsonb_build_object('sub',employee,'role','authenticated')::text,true);
 execute 'set local role authenticated';
 if not public.portfleet_staff_can_create_request() or public.portfleet_staff_detail_access() is distinct from '["requests"]'::jsonb then raise exception 'PERMISSION_READ_FAILED';end if;
 j:=public.portfleet_staff_overview();
 if (j#>>'{requests,assets}')::int<>1 or not (j?'fuel') or j?'parts' then raise exception 'SUMMARY_SCOPE_FAILED';end if;
 begin perform public.portfleet_staff_records('fuel',0);raise exception 'SUMMARY_ONLY_DETAILS_ALLOWED';exception when insufficient_privilege then null;end;
 begin perform public.portfleet_staff_records('assets',0);raise exception 'UNLISTED_SECTION_ALLOWED';exception when invalid_parameter_value then null;end;
 j:=public.portfleet_staff_add_request(id1,'Test Dept','Test purpose',st,en);
 if (j->>'revision')::bigint<>rev+2 then raise exception 'V1_STAFF_WRITE_FAILED';end if;
 if public.portfleet_staff_add_request(id1,'Test Dept','Test purpose',st,en) is distinct from j then raise exception 'V1_RETRY_FAILED';end if;
 execute 'reset role';
 if portfleet_v2.set_write_authority(u,rev+2,'v2')<>'v2' then raise exception 'STAFF_V2_SWITCH_FAILED';end if;
 execute 'set local role authenticated';
 j:=public.portfleet_staff_add_request(id2,'Test Dept','Second purpose',st,en);
 if (j->>'revision')::bigint<>rev+3 then raise exception 'V2_STAFF_WRITE_FAILED';end if;
 if public.portfleet_staff_add_request(id2,'Test Dept','Second purpose',st,en) is distinct from j then raise exception 'V2_RETRY_FAILED';end if;
 begin perform public.portfleet_staff_add_request(id2,'Test Dept','Altered',st,en);raise exception 'ID_REUSE_ALLOWED';exception when invalid_parameter_value then if sqlerrm<>'DUPLICATE_REQUEST_ID' then raise;end if;end;
 j:=public.portfleet_staff_records('requests',0);
 if (j->>'total')::int<>2 or jsonb_array_length(j->'rows')<>2 or j->'rows'->0?'purpose' or j->'rows'->0?'created_by' then raise exception 'STAFF_DETAILS_SCOPE_FAILED';end if;
 j:=public.portfleet_staff_records('requests',1);
 if (j->>'total')::int<>2 or jsonb_array_length(j->'rows')<>1 then raise exception 'PAGINATION_FAILED';end if;
 begin perform public.portfleet_read_v2();raise exception 'OWNER_READ_ALLOWED';exception when insufficient_privilege then null;end;
 begin perform public.portfleet_staff_update_v811(employee,1,true,array['requests','parts'],'Test','Test','Test','T1',array['requests','parts'],true);raise exception 'SELF_ESCALATION_ALLOWED';exception when insufficient_privilege then null;end;
 if public.portfleet_personal_save(0,personal)<>1 then raise exception 'PERSONAL_SAVE_FAILED';end if;
 execute 'reset role';
 if (select count(*) from portfleet_v2.requests where owner_id=u and record_id in (id1::text,id2::text))<>2 or (select count(*) from public.portfleet_staff_operations where id in (id1,id2) and actor_id=employee)<>2 then raise exception 'STAFF_WRITE_RECONCILIATION_FAILED';end if;
 if (select count(*) from portfleet_v2.verify_owner(u) where exact_match)<>12 then raise exception 'PROJECTION_MISMATCH';end if;
 perform set_config('request.jwt.claim.sub',outsider::text,true);
 perform set_config('request.jwt.claims',jsonb_build_object('sub',outsider,'role','authenticated')::text,true);
 execute 'set local role authenticated';
 if public.portfleet_staff_can_create_request() then raise exception 'OUTSIDER_PERMISSION';end if;
 begin perform public.portfleet_staff_add_request(gen_random_uuid(),'Test','Test',st,en);raise exception 'OUTSIDER_WRITE_ALLOWED';exception when insufficient_privilege then null;end;
 if exists(select 1 from public.portfleet_personal_state where user_id=employee) then raise exception 'PERSONAL_DATA_LEAK';end if;
 execute 'reset role';
 perform set_config('request.jwt.claim.sub',u::text,true);
 perform set_config('request.jwt.claims',jsonb_build_object('sub',u,'role','authenticated')::text,true);
 execute 'set local role authenticated';
 if jsonb_array_length(public.portfleet_staff_operation_list())<2 then raise exception 'OWNER_AUDIT_MISSING';end if;
 if public.portfleet_staff_update_v811(employee,1,false,'{}','Test','Test','Test','T1','{}',false)<>2 then raise exception 'REVOCATION_FAILED';end if;
 begin perform public.portfleet_staff_update_v811(employee,1,true,array['requests'],'Test','Test','Test','T1',array['requests'],true);raise exception 'STALE_GRANT_ACCEPTED';exception when serialization_failure then null;end;
 execute 'reset role';
 perform set_config('request.jwt.claim.sub',employee::text,true);
 perform set_config('request.jwt.claims',jsonb_build_object('sub',employee,'role','authenticated')::text,true);
 execute 'set local role authenticated';
 if public.portfleet_staff_can_create_request() or public.portfleet_staff_detail_access() is distinct from '[]'::jsonb then raise exception 'REVOKED_PERMISSION_VISIBLE';end if;
 begin perform public.portfleet_staff_overview();raise exception 'REVOKED_READ_ALLOWED';exception when insufficient_privilege then null;end;
 begin perform public.portfleet_staff_add_request(id2,'Test Dept','Second purpose',st,en);raise exception 'REVOKED_RETRY_ALLOWED';exception when insufficient_privilege then null;end;
 execute 'reset role';
 if portfleet_v2.set_write_authority(u,rev+3,'v1')<>'v1' then raise exception 'STAFF_ROLLBACK_MODE_FAILED';end if;
 if (select count(*) from portfleet_v2.verify_owner(u) where exact_match)<>12 then raise exception 'FINAL_RECONCILIATION_FAILED';end if;
 raise exception 'ROLLBACK_STAFF_TEST' using errcode='PZ001';
 exception when sqlstate 'PZ001' then if sqlerrm<>'ROLLBACK_STAFF_TEST' then raise;end if;end;
 if exists(select 1 from auth.users where id in (employee,outsider,unconfirmed))
 or exists(select 1 from public.portfleet_staff_access where user_id=employee)
 or exists(select 1 from public.portfleet_staff_operations where id in (id1,id2))
 or exists(select 1 from public.portfleet_personal_state where user_id=employee)
 or not exists(select 1 from public.portfleet_state where owner_id=u and revision=rev and snapshot=s)
 or portfleet_v2.write_authority(u)<>'v1' then raise exception 'STAFF_TEST_DATA_REMAINS';end if;
end $test$;
select 'PASS' as staff_v2_rehearsal;

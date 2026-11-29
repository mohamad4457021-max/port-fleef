-- Read-only session and endpoint regression assertions; no synthetic Auth users,
-- session creation/deletion, JWT manipulation, or business writes.
do $test$
declare cmd text; denied integer:=0;
begin
 if auth.uid() is not null then raise exception 'NO_IDENTITY_TEST_REQUIRED';end if;
 if portfleet_guard.session_uuid(null) is not null or portfleet_guard.session_uuid('') is not null
 or portfleet_guard.session_uuid('invalid') is not null
 or portfleet_guard.session_uuid('00000000-0000-0000-0000-00000000000G') is not null
 or portfleet_guard.session_uuid('00000000-0000-0000-0000-000000000001') is distinct from '00000000-0000-0000-0000-000000000001'::uuid
 then raise exception 'SESSION_UUID_PARSE_FAILED';end if;
 if portfleet_guard.account_active() or portfleet_guard.owner_active() then raise exception 'MISSING_SESSION_ACCEPTED';end if;
 if has_function_privilege('authenticated','portfleet_guard.session_uuid(text)','EXECUTE') or has_function_privilege('anon','portfleet_guard.account_active()','EXECUTE') then raise exception 'PRIVATE_SESSION_HELPER_EXPOSED';end if;
 execute 'set local role authenticated';
 if exists(select 1 from public.portfleet_owner) or exists(select 1 from public.portfleet_state) or exists(select 1 from public.portfleet_personal_state) then raise exception 'IDENTITYLESS_TABLE_READ_ALLOWED';end if;
 foreach cmd in array array[
 'select public.portfleet_archive_list()',
 'select public.portfleet_archive_read(1)',
 'select public.portfleet_dashboard_report(''month'')',
 'select public.portfleet_personal_save(0,''{}''::jsonb)',
 'select public.portfleet_read_v2()',
 'select public.portfleet_save(0,''{}''::jsonb)',
 'select public.portfleet_staff_add_request(''00000000-0000-0000-0000-000000000001''::uuid,''Test'',''Test'',''2026-11-29T08:00'',''2026-11-29T10:00'')',
 'select public.portfleet_staff_directory()',
 'select public.portfleet_staff_history_list()',
 'select public.portfleet_staff_operation_list()',
 'select public.portfleet_staff_overview()',
 'select public.portfleet_staff_records(''requests'',0)',
 'select public.portfleet_staff_update_v811(''00000000-0000-0000-0000-000000000001''::uuid,0,false,''{}'',''Test'',''Test'',''Test'',''Test'',''{}'',false)'
 ] loop
  begin
   execute cmd;
   raise exception 'IDENTITYLESS_ENDPOINT_ACCEPTED';
  exception when insufficient_privilege then denied:=denied+1;end;
 end loop;
 if denied<>13 or public.portfleet_staff_can_create_request() or public.portfleet_staff_detail_access() is distinct from '[]'::jsonb then raise exception 'SESSION_ENDPOINT_GATE_FAILED';end if;
 execute 'reset role';
end $test$;
select 'PASS' as session_guard_rehearsal,13 as denied_endpoints,2 as default_denied_permission_endpoints;

-- Fail-closed catalog assertions and no-identity negative tests.
-- No test user creation or production data writes.
do $test$
declare n bigint; r record;
begin
 if auth.uid() is not null then raise exception 'NO_IDENTITY_TEST_REQUIRED';end if;
 if exists(select 1 from pg_class c join pg_namespace nsp on nsp.oid=c.relnamespace
 where c.relkind in ('r','p') and (nsp.nspname in ('portfleet_v2','portfleet_guard') or (nsp.nspname='public' and c.relname like 'portfleet_%'))
 and (not c.relrowsecurity or has_table_privilege('anon',c.oid,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE') or has_table_privilege('authenticated',c.oid,'INSERT,UPDATE,DELETE,TRUNCATE'))) then raise exception 'UNSAFE_TABLE_GRANT';end if;
 if exists(select 1 from pg_proc p join pg_namespace nsp on nsp.oid=p.pronamespace where nsp.nspname='portfleet_v2_api'
 and (has_function_privilege('anon',p.oid,'EXECUTE') or has_function_privilege('authenticated',p.oid,'EXECUTE'))) then raise exception 'EXPERIMENTAL_API_EXPOSED';end if;
 if has_schema_privilege('authenticated','portfleet_v2_api','USAGE') then raise exception 'EXPERIMENTAL_SCHEMA_EXPOSED';end if;
 if exists(select 1 from pg_proc p join pg_namespace nsp on nsp.oid=p.pronamespace where nsp.nspname='public'
 and p.proname in ('portfleet_staff_list','portfleet_staff_set','portfleet_staff_update','portfleet_staff_update_v810') and has_function_privilege('authenticated',p.oid,'EXECUTE')) then raise exception 'LEGACY_API_EXPOSED';end if;
 if exists(select 1 from pg_proc p join pg_namespace nsp on nsp.oid=p.pronamespace where nsp.nspname='public' and p.proname like 'portfleet_%'
 and (has_function_privilege('anon',p.oid,'EXECUTE') or not coalesce(p.proconfig @> array['search_path=""'],false))) then raise exception 'UNSAFE_PUBLIC_RPC';end if;
 if (select count(*) from pg_trigger where tgname in ('staff_history_append_only','staff_operations_append_only') and tgenabled='O')<>2 then raise exception 'AUDIT_GUARD_MISSING';end if;
 if portfleet_guard.account_active() or portfleet_guard.owner_active() then raise exception 'IDENTITYLESS_ACCOUNT_ACCEPTED';end if;
 execute 'set local role authenticated';
 if exists(select 1 from public.portfleet_owner) or exists(select 1 from public.portfleet_state) or exists(select 1 from public.portfleet_personal_state) then raise exception 'IDENTITYLESS_READ_ALLOWED';end if;
 begin
  perform public.portfleet_read_v2();
  raise exception 'IDENTITYLESS_V2_READ_ALLOWED';
 exception when insufficient_privilege then null;end;
 begin
  perform public.portfleet_archive_list();
  raise exception 'IDENTITYLESS_ARCHIVE_ALLOWED';
 exception when insufficient_privilege then null;end;
 begin
  perform public.portfleet_save(0,'{}'::jsonb);
  raise exception 'IDENTITYLESS_SAVE_ALLOWED';
 exception when insufficient_privilege then null;end;
 begin
  perform public.portfleet_staff_directory();
  raise exception 'IDENTITYLESS_DIRECTORY_ALLOWED';
 exception when insufficient_privilege then null;end;
 begin
  perform public.portfleet_staff_records('requests',0);
  raise exception 'IDENTITYLESS_STAFF_READ_ALLOWED';
 exception when insufficient_privilege then null;end;
 if public.portfleet_staff_can_create_request() or public.portfleet_staff_detail_access() is distinct from '[]'::jsonb then raise exception 'IDENTITYLESS_PERMISSION_ALLOWED';end if;
 execute 'reset role';
 -- The statement-level audit guards must reject even an empty UPDATE or DELETE.
 begin
  update public.portfleet_staff_history set changed_at=changed_at where false;
  raise exception 'HISTORY_UPDATE_ALLOWED';
 exception when object_not_in_prerequisite_state then if sqlerrm<>'AUDIT_APPEND_ONLY' then raise;end if;end;
 begin
  delete from public.portfleet_staff_operations where false;
  raise exception 'OPERATIONS_DELETE_ALLOWED';
 exception when object_not_in_prerequisite_state then if sqlerrm<>'AUDIT_APPEND_ONLY' then raise;end if;end;
end $test$;
select 'PASS' as security_hardening_rehearsal;

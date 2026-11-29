-- Rehearse the quota against the actual indexed ledger within a subtransaction.
-- Generated identifiers do not represent real accounts. No Auth changes or
-- permanent audit/operational records. Do not run outside the rollback block.
do $test$
declare fixture_owner uuid:=gen_random_uuid(); fixture_actor uuid:=gen_random_uuid(); other_actor uuid:=gen_random_uuid(); other_owner uuid:=gen_random_uuid(); t timestamptz:=clock_timestamp();
begin
 begin
  insert into public.portfleet_staff_operations(id,actor_id,actor_email,actor_name,owner_id,operation,payload,resulting_revision,created_at)
  select gen_random_uuid(),fixture_actor,'','Synthetic quota rehearsal',fixture_owner,'create_service_request','{}'::jsonb,1,t-interval '10 seconds' from generate_series(1,19);
  insert into public.portfleet_staff_operations(id,actor_id,actor_email,actor_name,owner_id,operation,payload,resulting_revision,created_at)
  select gen_random_uuid(),fixture_actor,'','Synthetic quota rehearsal',fixture_owner,'create_service_request','{}'::jsonb,1,t-interval '60 seconds' from generate_series(1,3);
  insert into public.portfleet_staff_operations(id,actor_id,actor_email,actor_name,owner_id,operation,payload,resulting_revision,created_at)
  select gen_random_uuid(),other_actor,'','Synthetic quota rehearsal',fixture_owner,'create_service_request','{}'::jsonb,1,t-interval '10 seconds' from generate_series(1,20);
  insert into public.portfleet_staff_operations(id,actor_id,actor_email,actor_name,owner_id,operation,payload,resulting_revision,created_at)
  select gen_random_uuid(),fixture_actor,'','Synthetic quota rehearsal',other_owner,'create_service_request','{}'::jsonb,1,t-interval '10 seconds' from generate_series(1,20);
  if portfleet_guard.staff_request_limit_reached(fixture_owner,fixture_actor,t) then raise exception 'NINETEEN_REQUESTS_WRONGLY_BLOCKED';end if;
  if not portfleet_guard.staff_request_limit_reached(fixture_owner,other_actor,t) or not portfleet_guard.staff_request_limit_reached(other_owner,fixture_actor,t) then raise exception 'OTHER_QUOTA_INCORRECT';end if;
  insert into public.portfleet_staff_operations(id,actor_id,actor_email,actor_name,owner_id,operation,payload,resulting_revision,created_at)
  values(gen_random_uuid(),fixture_actor,'','Synthetic quota rehearsal',fixture_owner,'create_service_request','{}'::jsonb,1,t);
  if not portfleet_guard.staff_request_limit_reached(fixture_owner,fixture_actor,t) then raise exception 'TWENTIETH_REQUEST_NOT_COUNTED';end if;
  if portfleet_guard.staff_request_limit_reached(fixture_owner,fixture_actor,t+interval '61 seconds') then raise exception 'WINDOW_DID_NOT_RESET';end if;
  raise exception 'ROLLBACK_QUOTA_TEST' using errcode='PZ001';
 exception when sqlstate 'PZ001' then if sqlerrm<>'ROLLBACK_QUOTA_TEST' then raise;end if;end;
 if exists(select 1 from public.portfleet_staff_operations where owner_id in (fixture_owner,other_owner)) then raise exception 'QUOTA_FIXTURE_REMAINS';end if;
 if has_function_privilege('authenticated','portfleet_guard.staff_request_limit_reached(uuid,uuid,timestamptz)','EXECUTE') then raise exception 'QUOTA_HELPER_EXPOSED';end if;
 if not exists(select 1 from pg_index i join pg_class c on c.oid=i.indexrelid where c.relname='staff_request_recent_idx' and i.indisvalid) then raise exception 'QUOTA_INDEX_MISSING';end if;
end $test$;
select 'PASS' as staff_rate_limit_rehearsal;

-- Rehearsal for the current empty central workspace, PostgreSQL/Supabase roles.
-- All operational changes are rolled back in a subtransaction.
do $test$
declare u uuid; rev bigint; s jsonb; good jsonb; bad jsonb; other jsonb; got bigint; n bigint;
begin
 select owner_id,revision,snapshot into strict u,rev,s from public.portfleet_state;
 if jsonb_array_length(s->'assets')<>0 then raise exception 'REHEARSAL_REQUIRES_EMPTY_ASSETS';end if;
 good:=jsonb_set(s,'{assets}','[{"id":"__atomic_test__","code":"__ATOMIC_TEST__","type":"رافعة","meter":0,"tank":100,"status":"جاهزة","safe":"نعم"}]'::jsonb);
 bad:=jsonb_set(good,'{assets,0,type}','"غير صالح"'::jsonb);
 other:=jsonb_set(good,'{assets,0,meter}','1'::jsonb);
 begin
  perform set_config('request.jwt.claim.sub',u::text,true);
  perform set_config('request.jwt.claims',jsonb_build_object('sub',u,'role','authenticated')::text,true);
  execute 'set local role authenticated';
  got:=public.portfleet_save(rev,good);
  if got<>rev+1 then raise exception 'FIRST_SAVE_FAILED';end if;
  got:=public.portfleet_save(rev,good);
  if got<>rev+1 then raise exception 'RETRY_FAILED';end if;
  begin
   perform public.portfleet_save(rev,other);
   raise exception 'STALE_OVERWRITE_ACCEPTED';
  exception when serialization_failure then
   if sqlerrm<>'REVISION_CONFLICT' then raise;end if;
  end;
  begin
   perform public.portfleet_save(rev+1,bad);
   raise exception 'INVALID_PROJECTION_ACCEPTED';
  exception when invalid_parameter_value then
   if sqlerrm<>'PROJECTION_VALIDATION_FAILED' then raise;end if;
  end;
  execute 'reset role';
  if not exists(select 1 from public.portfleet_state where owner_id=u and revision=rev+1 and snapshot=good) then raise exception 'SOURCE_ROLLBACK_FAILED';end if;
  if not exists(select 1 from portfleet_v2.projection_status where owner_id=u and state='ready' and projected_revision=rev+1 and source_revision=rev+1) then raise exception 'PROJECTION_ROLLBACK_FAILED';end if;
  if (select count(*) from portfleet_v2.verify_owner(u) where exact_match)<>12 then raise exception 'RECONCILIATION_FAILED';end if;
  if exists(select 1 from public.portfleet_secure_archive where owner_id=u and revision>=rev+1) then raise exception 'FAILED_SAVE_ARCHIVED';end if;
  perform set_config('request.jwt.claim.sub','ffffffff-ffff-4fff-8fff-ffffffffffff',true);
  perform set_config('request.jwt.claims','{"sub":"ffffffff-ffff-4fff-8fff-ffffffffffff","role":"authenticated"}',true);
  execute 'set local role authenticated';
  begin
   perform public.portfleet_save(rev+1,good);
   raise exception 'UNAUTHORIZED_WRITE_ACCEPTED';
  exception when insufficient_privilege then
   if sqlerrm<>'OWNER_REQUIRED' then raise;end if;
  end;
  execute 'reset role';
  raise exception 'ROLLBACK_ATOMIC_REHEARSAL' using errcode='PZ001';
 exception when sqlstate 'PZ001' then
  if sqlerrm<>'ROLLBACK_ATOMIC_REHEARSAL' then raise;end if;
 end;
 if not exists(select 1 from public.portfleet_state where owner_id=u and revision=rev and snapshot=s) then raise exception 'SOURCE_CHANGED';end if;
 if (select count(*) from portfleet_v2.verify_owner(u) where exact_match)<>12 then raise exception 'FINAL_RECONCILIATION_FAILED';end if;
 if not exists(select 1 from portfleet_v2.projection_status where owner_id=u and state='ready' and projected_revision=rev and source_revision=rev) then raise exception 'FINAL_STATUS_FAILED';end if;
end $test$;
select 'PASS' as atomic_projection_rehearsal;

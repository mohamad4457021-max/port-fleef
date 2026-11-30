-- Rollback-only V2-primary pilot on current empty central asset registry.
do $test$
declare u uuid; rev bigint; s jsonb; a jsonb; b jsonb; c jsonb; bad jsonb; r record; mode text;
begin
 select owner_id,revision,snapshot into strict u,rev,s from public.portfleet_state;
 if portfleet_v2.write_authority(u)<>'v1' or jsonb_array_length(s->'assets')<>0 then raise exception 'PILOT_REHEARSAL_PRECONDITIONS';end if;
 a:=jsonb_set(s,'{assets}','[{"id":"pilot-a","code":"PILOT-A","type":"رافعة","meter":0,"tank":100,"status":"جاهزة","safe":"نعم"},{"id":"pilot-b","code":"PILOT-B","type":"رافعة","meter":0,"tank":100,"status":"جاهزة","safe":"نعم"}]'::jsonb);
 b:=jsonb_set(a,'{assets,0,meter}','10');
 c:=jsonb_set(jsonb_set(b,'{assets,0,code}','"PILOT-B"'),'{assets,1,code}','"PILOT-A"');
 bad:=jsonb_set(c,'{assets,0,meter}','9');
 begin
 perform set_config('request.jwt.claim.sub',u::text,true);
 perform set_config('request.jwt.claims',jsonb_build_object('sub',u,'role','authenticated')::text,true);
 execute 'set local role authenticated';
 if public.portfleet_save(rev,a)<>rev+1 then raise exception 'V1_SAVE_FAILED';end if;
 begin perform portfleet_v2.set_write_authority(u,rev+1,'v2');raise exception 'CLIENT_SWITCH_ACCEPTED';
 exception when insufficient_privilege then null;end;
 execute 'reset role';
 if portfleet_v2.set_write_authority(u,rev+1,'v2')<>'v2' then raise exception 'SWITCH_FAILED';end if;
 if portfleet_v2.write_authority(u)<>'v2' then raise exception 'MODE_NOT_V2';end if;
 -- Direct V1 update without a prepared V2 revision must be rejected.
 begin
 update public.portfleet_state set snapshot=b,revision=rev+2 where owner_id=u;
 raise exception 'LEGACY_WRITE_ACCEPTED';
 exception when object_not_in_prerequisite_state then if sqlerrm<>'V2_PRIMARY_WRITE_REQUIRED' then raise;end if;end;
 execute 'set local role authenticated';
 if public.portfleet_save(rev+1,b)<>rev+2 then raise exception 'V2_SAVE_FAILED';end if;
 if public.portfleet_save(rev+1,b)<>rev+2 then raise exception 'V2_RETRY_FAILED';end if;
 begin perform public.portfleet_save(rev+1,c);raise exception 'STALE_WRITE_ACCEPTED';
 exception when serialization_failure then if sqlerrm<>'REVISION_CONFLICT' then raise;end if;end;
 select * into strict r from public.portfleet_read_v2();
 if r.revision<>rev+2 or r.snapshot is distinct from b then raise exception 'V2_READ_FAILED';end if;
 if public.portfleet_save(rev+2,c)<>rev+3 then raise exception 'V2_KEY_SWAP_FAILED';end if;
 begin perform public.portfleet_save(rev+3,bad);raise exception 'INVALID_METER_ACCEPTED';
 exception when invalid_parameter_value then if sqlerrm<>'CENTRAL_METER_REGRESSION' then raise;end if;end;
 execute 'reset role';
 if not exists(select 1 from public.portfleet_state where owner_id=u and revision=rev+3 and snapshot=c) then raise exception 'MIRROR_ROLLBACK_FAILED';end if;
 if (select refresh_mode from portfleet_v2.projection_status where owner_id=u)<>'fallback' then raise exception 'EXPECTED_FALLBACK';end if;
 if (select count(*) from portfleet_v2.verify_owner(u) where exact_match)<>12 then raise exception 'V2_RECONCILIATION_FAILED';end if;
 if (select count(*) from portfleet_guard.central_commit where owner_id=u and revision>rev)<>3 then raise exception 'V2_COMMIT_COUNT';end if;
 if portfleet_v2.set_write_authority(u,rev+3,'v1')<>'v1' then raise exception 'ROLLBACK_MODE_FAILED';end if;
 if not exists(select 1 from public.portfleet_state where owner_id=u and revision=rev+3 and snapshot=c) then raise exception 'ROLLBACK_DISCARDED_NEW_DATA';end if;
 execute 'set local role authenticated';
 if public.portfleet_save(rev+3,c)<>rev+4 then raise exception 'V1_RESUME_FAILED';end if;
 execute 'reset role';
 if (select count(*) from portfleet_v2.authority_history where owner_id=u)<>2 then raise exception 'MODE_AUDIT_FAILED';end if;
 if (select count(*) from portfleet_v2.verify_owner(u) where exact_match)<>12 then raise exception 'FINAL_RECONCILIATION_FAILED';end if;
 raise exception 'ROLLBACK_PRIMARY_PILOT' using errcode='PZ001';
 exception when sqlstate 'PZ001' then if sqlerrm<>'ROLLBACK_PRIMARY_PILOT' then raise;end if;
 end;
 if portfleet_v2.write_authority(u)<>'v1' or not exists(select 1 from public.portfleet_state where owner_id=u and revision=rev and snapshot=s) or exists(select 1 from portfleet_v2.authority_history where owner_id=u) or exists(select 1 from portfleet_guard.central_commit where owner_id=u and revision>rev) then raise exception 'PILOT_DATA_REMAINS';end if;
 if (select count(*) from portfleet_v2.verify_owner(u) where exact_match)<>12 then raise exception 'FINAL_PROJECTION_CHANGED';end if;
end $test$;
select 'PASS' as primary_write_pilot_rehearsal;

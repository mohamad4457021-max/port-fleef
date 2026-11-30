-- Rollback-only live rehearsal for an empty asset registry.
do $test$
declare u uuid; rev bigint; s jsonb; a jsonb; b jsonb; c jsonb; swapped jsonb; bad jsonb; stable_tid tid; n bigint; mode text; writes bigint;
begin
 select owner_id,revision,snapshot into strict u,rev,s from public.portfleet_state;
 if jsonb_array_length(s->'assets')<>0 then raise exception 'REHEARSAL_REQUIRES_EMPTY_ASSETS';end if;
 a:=jsonb_set(s,'{assets}',(select jsonb_agg(jsonb_build_object('id','delta-'||i,'code','DELTA-'||i,'type','رافعة','meter',0,'tank',100,'status','جاهزة','safe','نعم') order by i) from generate_series(1,100) i));
 b:=jsonb_set(a,'{assets,49,meter}','10'::jsonb);
 c:=jsonb_set(b,'{assets}',(select jsonb_agg(v order by ord desc) from jsonb_array_elements(b->'assets') with ordinality t(v,ord)));
 swapped:=jsonb_set(jsonb_set(c,'{assets,0,code}','"DELTA-99"'),'{assets,1,code}','"DELTA-100"');
 bad:=jsonb_set(swapped,'{assets,0,type}','"غير صالح"');
 begin
 perform set_config('request.jwt.claim.sub',u::text,true);
 perform set_config('request.jwt.claims',jsonb_build_object('sub',u,'role','authenticated')::text,true);
 execute 'set local role authenticated';
 if public.portfleet_save(rev,a)<>rev+1 then raise exception 'INITIAL_SAVE_FAILED';end if;
 execute 'reset role';
 select ctid into stable_tid from portfleet_v2.assets where owner_id=u and record_id='delta-1';
 execute 'set local role authenticated';
 if public.portfleet_save(rev+1,b)<>rev+2 then raise exception 'DELTA_SAVE_FAILED';end if;
 execute 'reset role';
 select refresh_mode,delta_rows into mode,writes from portfleet_v2.projection_status where owner_id=u;
 if mode<>'delta' or writes<>1 then raise exception 'EXPECTED_ONE_ROW_DELTA: %, %',mode,writes;end if;
 if (select ctid from portfleet_v2.assets where owner_id=u and record_id='delta-1') is distinct from stable_tid then raise exception 'UNCHANGED_ROW_REWRITTEN';end if;
 if (select meter from portfleet_v2.assets where owner_id=u and record_id='delta-50')<>10 then raise exception 'METER_NOT_PROJECTED';end if;
 execute 'set local role authenticated';
 if public.portfleet_save(rev+2,c)<>rev+3 then raise exception 'REORDER_FAILED';end if;
 execute 'reset role';
 if (select refresh_mode from portfleet_v2.projection_status where owner_id=u)<>'delta' then raise exception 'REORDER_NOT_DELTA';end if;
 if (select count(*) from portfleet_v2.verify_owner(u) where exact_match)<>12 then raise exception 'ORDER_MISMATCH';end if;
 execute 'set local role authenticated';
 if public.portfleet_save(rev+3,swapped)<>rev+4 then raise exception 'SWAP_FAILED';end if;
 execute 'reset role';
 if (select refresh_mode from portfleet_v2.projection_status where owner_id=u)<>'fallback' then raise exception 'EXPECTED_SAFE_FALLBACK';end if;
 execute 'set local role authenticated';
 begin
 perform public.portfleet_save(rev+4,bad);
 raise exception 'INVALID_DELTA_ACCEPTED';
 exception when invalid_parameter_value then if sqlerrm<>'PROJECTION_VALIDATION_FAILED' then raise;end if;end;
 if public.portfleet_save(rev+4,swapped)<>rev+5 then raise exception 'NO_CHANGE_SAVE_FAILED';end if;
 execute 'reset role';
 if (select delta_rows from portfleet_v2.projection_status where owner_id=u)<>0 then raise exception 'NO_CHANGE_REWROTE_ROWS';end if;
 execute 'set local role authenticated';
 if public.portfleet_save(rev+5,s)<>rev+6 then raise exception 'DELETE_FAILED';end if;
 execute 'reset role';
 if exists(select 1 from portfleet_v2.assets where owner_id=u) then raise exception 'DELETIONS_NOT_PROJECTED';end if;
 if (select count(*) from portfleet_v2.verify_owner(u) where exact_match)<>12 then raise exception 'RECONCILIATION_FAILED';end if;
 raise exception 'ROLLBACK_DELTA_TEST' using errcode='PZ001';
 exception when sqlstate 'PZ001' then if sqlerrm<>'ROLLBACK_DELTA_TEST' then raise;end if;
 end;
 if not exists(select 1 from public.portfleet_state where owner_id=u and revision=rev and snapshot=s) then raise exception 'SOURCE_CHANGED';end if;
 if (select count(*) from portfleet_v2.verify_owner(u) where exact_match)<>12 then raise exception 'FINAL_RECONCILIATION_FAILED';end if;
end $test$;
select 'PASS' as incremental_projection_rehearsal;

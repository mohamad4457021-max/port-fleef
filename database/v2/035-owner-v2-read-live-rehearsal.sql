-- Rollback-only rehearsal, requires empty operational workspace.
do $test$
declare u uuid; rev bigint; s jsonb; a jsonb; b jsonb; c jsonb; bad jsonb; d date:=(now() at time zone 'Asia/Damascus')::date; k text; expected text; got record;
begin
 select owner_id,revision,snapshot into strict u,rev,s from public.portfleet_state;
 if exists(select 1 from unnest(array['assets','staff','requests','assignments','cranes','fuel','work','plans','parts','moves','oils']) t(k) where jsonb_array_length(s->t.k)>0) then raise exception 'EMPTY_WORKSPACE_REQUIRED';end if;
 a:=jsonb_set(jsonb_set(jsonb_set(jsonb_set(jsonb_set(jsonb_set(s,
 '{assets}','[{"id":"tc","code":"TC","type":"سيارة خدمة","meter":0,"tank":60,"status":"جاهزة","safe":"نعم"},{"id":"tr","code":"TR","type":"رافعة","meter":0,"tank":100,"status":"جاهزة","safe":"نعم"},{"id":"td","code":"TD","type":"سيارة مخصصة","meter":0,"tank":60,"status":"جاهزة","safe":"نعم"},{"id":"tw","code":"TW","type":"رافعة","meter":0,"tank":100,"status":"صيانة","safe":"لا"}]'::jsonb),
 '{staff}',jsonb_build_array(jsonb_build_object('id','te','code','TE','name','Test Driver','role','سائق','qual','سيارة خدمة','expiry',d+365),jsonb_build_object('id','to','code','TO','name','Test Operator','role','مشغل','qual','رافعة','expiry',d+365))),
 '{requests}',jsonb_build_array(jsonb_build_object('id','tq','asset','tc','driver','te','status','معتمد','start',d::text||'T08:00','end',d::text||'T10:00'))),
 '{cranes}',jsonb_build_array(jsonb_build_object('id','ts','asset','tr','operator','to','date',d,'shift','أ','work',6,'wait',1,'down',0,'tons',10,'fuel',5))),
 '{assignments}',jsonb_build_array(jsonb_build_object('id','ta','asset','td','date',d-2,'quota',100))),
 '{work}',jsonb_build_array(jsonb_build_object('id','tj','asset','tw','date',d,'status','بلاغ','cost',0)));
 b:=jsonb_set(jsonb_set(jsonb_set(jsonb_set(a,'{requests,0,status}','"منطلق"'),'{requests,0,startMeter}','100'),'{assets,0,meter}','100'),'{assets,0,status}','"قيد التشغيل"');
 c:=jsonb_set(jsonb_set(jsonb_set(jsonb_set(b,'{requests,0,status}','"مغلق"'),'{requests,0,endMeter}','150'),'{assets,0,meter}','150'),'{assets,0,status}','"جاهزة"');
 begin
 perform set_config('request.jwt.claim.sub',u::text,true);
 perform set_config('request.jwt.claims',jsonb_build_object('sub',u,'role','authenticated')::text,true);
 execute 'set local role authenticated';
 if public.portfleet_save(rev,a)<>rev+1 then raise exception 'INITIAL_FAILED';end if;
 select * into strict got from public.portfleet_read_v2();
 if got.revision<>rev+1 or got.snapshot is distinct from a then raise exception 'V2_INITIAL_READ_MISMATCH';end if;
 perform set_config('request.jwt.claim.sub','ffffffff-ffff-4fff-8fff-ffffffffffff',true);
 perform set_config('request.jwt.claims','{"sub":"ffffffff-ffff-4fff-8fff-ffffffffffff","role":"authenticated"}',true);
 begin perform public.portfleet_read_v2();raise exception 'UNAUTHORIZED_READ_ACCEPTED';
 exception when insufficient_privilege then if sqlerrm<>'OWNER_REQUIRED' then raise;end if;end;
 perform set_config('request.jwt.claim.sub',u::text,true);
 perform set_config('request.jwt.claims',jsonb_build_object('sub',u,'role','authenticated')::text,true);
 foreach k in array array['overlap','shift','work','assignment','driver'] loop
 if k='overlap' then bad:=jsonb_set(a,'{requests}',(a->'requests')||jsonb_build_array(jsonb_build_object('id','tq2','asset','tc','driver','te','status','معتمد','start',d::text||'T09:00','end',d::text||'T11:00')));expected:='CENTRAL_BOOKING_CONFLICT';
 elsif k='shift' then bad:=jsonb_set(a,'{cranes}',(a->'cranes')||jsonb_build_array(jsonb_build_object('id','ts2','asset','tr','operator','to','date',d,'shift','ب','work',12,'wait',1,'down',0,'tons',10,'fuel',5)));expected:='CENTRAL_CRANE_SHIFT_INVALID';
 elsif k='work' then bad:=jsonb_set(jsonb_set(a,'{assets,3,status}','"جاهزة"'),'{assets,3,safe}','"نعم"');expected:='CENTRAL_OPEN_WORK_CONFLICT';
 elsif k='assignment' then bad:=jsonb_set(a,'{assignments}',(a->'assignments')||jsonb_build_array(jsonb_build_object('id','ta2','asset','td','date',d-3,'returned',d-1,'quota',50)));expected:='CENTRAL_ASSIGNMENT_CONFLICT';
 else bad:=jsonb_set(jsonb_set(a,'{requests,0,status}','"منطلق"'),'{requests,0,driver}','"to"');expected:='CENTRAL_DRIVER_QUALIFICATION_INVALID';
 end if;
 begin perform public.portfleet_save(rev+1,bad);raise exception 'INVALID_ACCEPTED: %',k;
 exception when invalid_parameter_value then if sqlerrm<>expected then raise;end if;end;
 end loop;
 if public.portfleet_save(rev+1,b)<>rev+2 then raise exception 'DISPATCH_FAILED';end if;
 begin perform public.portfleet_save(rev+2,jsonb_set(b,'{requests}','[]'));raise exception 'ACTIVE_TRIP_DELETION_ACCEPTED';
 exception when invalid_parameter_value then if sqlerrm<>'CENTRAL_REQUEST_TRANSITION_INVALID' then raise;end if;end;
 begin perform public.portfleet_save(rev+2,jsonb_set(c,'{requests,0,endMeter}','99'));raise exception 'INVALID_METER_ACCEPTED';
 exception when invalid_parameter_value then if sqlerrm<>'CENTRAL_TRIP_METER_INVALID' then raise;end if;end;
 if public.portfleet_save(rev+2,c)<>rev+3 then raise exception 'RETURN_FAILED';end if;
 select * into strict got from public.portfleet_read_v2();
 if got.revision<>rev+3 or got.snapshot is distinct from c then raise exception 'V2_POST_RETURN_READ_MISMATCH';end if;
 execute 'reset role';
 -- Deliberately corrupt only the private projection, then confirm read fails closed.
 update portfleet_v2.assets set payload=jsonb_set(payload,'{code}','"WRONG"') where owner_id=u and record_id='tc';
 begin perform portfleet_v2.read_compat_snapshot(u);raise exception 'DIVERGENT_READ_ACCEPTED';
 exception when serialization_failure then if sqlerrm<>'V2_READ_RECONCILIATION_FAILED' then raise;end if;end;
 update portfleet_v2.assets set payload=(c->'assets'->0) where owner_id=u and record_id='tc';
 execute 'set local role authenticated';
 execute 'reset role';
 if (select count(*) from portfleet_v2.verify_owner(u) where exact_match)<>12 then raise exception 'PROJECTION_MISMATCH';end if;
 if (select count(*) from portfleet_guard.central_commit where owner_id=u and revision>rev)<>3 then raise exception 'AUDIT_COUNT';end if;
 raise exception 'ROLLBACK_OPERATION_TEST' using errcode='PZ001';
 exception when sqlstate 'PZ001' then if sqlerrm<>'ROLLBACK_OPERATION_TEST' then raise;end if;
 end;
 if not exists(select 1 from public.portfleet_state where owner_id=u and revision=rev and snapshot=s) or exists(select 1 from portfleet_guard.central_commit where owner_id=u and revision>rev) then raise exception 'TEST_DATA_REMAINS';end if;
end $test$;
select 'PASS' as v2_read_cutover_rehearsal;

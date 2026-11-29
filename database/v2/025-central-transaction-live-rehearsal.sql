-- Live rehearsal: use only an empty operational workspace, rollback all records.
do $test$
declare u uuid; rev bigint; s jsonb; d date:=(now() at time zone 'Asia/Damascus')::date;
 a jsonb; b jsonb; c jsonb; bad jsonb; expected text; x text; n bigint;
begin
 select owner_id,revision,snapshot into strict u,rev,s from public.portfleet_state;
 if exists(select 1 from unnest(array['assets','staff','requests','assignments','cranes','fuel','work','plans','parts','moves','oils']) k where jsonb_array_length(s->k)>0) then raise exception 'REHEARSAL_REQUIRES_EMPTY_WORKSPACE';end if;
 a:=jsonb_set(jsonb_set(jsonb_set(jsonb_set(s,
 '{assets}','[{"id":"test-a","code":"TEST-A","type":"رافعة","meter":0,"tank":100,"status":"جاهزة","safe":"نعم"}]'::jsonb),
 '{parts}','[{"id":"test-p","code":"TEST-P","name":"Test","qty":0,"min":0,"cost":4,"compat":"رافعة"}]'::jsonb),
 '{fuel}',jsonb_build_array(jsonb_build_object('id','test-f','kind','استلام','asset','','qty',100,'meter',0,'date',d))),
 '{work}',jsonb_build_array(jsonb_build_object('id','test-w','asset','test-a','status','معتمد','cost',0,'date',d)));
 b:=jsonb_set(jsonb_set(a,'{parts,0,qty}','5'),'{moves}',jsonb_build_array(jsonb_build_object('id','test-r','part','test-p','kind','استلام','work','','qty',5,'cost',4,'date',d)));
 c:=jsonb_set(jsonb_set(jsonb_set(jsonb_set(jsonb_set(b,'{parts,0,qty}','3'),
 '{assets,0,meter}','10'),'{moves}',(b->'moves')||jsonb_build_array(jsonb_build_object('id','test-i','part','test-p','kind','صرف','work','test-w','qty',2,'cost',4,'date',d))),
 '{fuel}',(b->'fuel')||jsonb_build_array(jsonb_build_object('id','test-fi','kind','صرف','asset','test-a','qty',20,'meter',10,'date',d))),
 '{oils}',jsonb_build_array(jsonb_build_object('id','test-o','asset','test-a','oil','زيت المحرك','qty',3,'meter',10,'date',d,'interval',100,'cost',12,'nextDate',d+30)));
 begin
 perform set_config('request.jwt.claim.sub',u::text,true);
 perform set_config('request.jwt.claims',jsonb_build_object('sub',u,'role','authenticated')::text,true);
 execute 'set local role authenticated';
 if public.portfleet_save(rev,a)<>rev+1 then raise exception 'INITIAL_SAVE_FAILED';end if;
 if public.portfleet_save(rev+1,b)<>rev+2 then raise exception 'RECEIPT_SAVE_FAILED';end if;
 if public.portfleet_save(rev+2,c)<>rev+3 then raise exception 'COMBINED_SAVE_FAILED';end if;
 if public.portfleet_save(rev+2,c)<>rev+3 then raise exception 'RETRY_FAILED';end if;
 foreach x in array array['stock','meter','edit','fuel','oil','incompatible'] loop
 if x='stock' then bad:=jsonb_set(c,'{parts,0,qty}','99');expected:='CENTRAL_STOCK_BALANCE_MISMATCH';
 elsif x='meter' then bad:=jsonb_set(c,'{assets,0,meter}','9');expected:='CENTRAL_METER_REGRESSION';
 elsif x='edit' then bad:=jsonb_set(c,'{fuel,0,qty}','101');expected:='CENTRAL_MOVEMENT_EDIT_FORBIDDEN';
 elsif x='fuel' then bad:=jsonb_set(jsonb_set(c,'{fuel}',(c->'fuel')||jsonb_build_array(jsonb_build_object('id','test-over','kind','صرف','asset','test-a','qty',110,'meter',10,'date',d))),'{fuel,0,qty}','100');
 -- Historical balance failure is caught by the projection before central validation.
 expected:='PROJECTION_VALIDATION_FAILED';
 elsif x='oil' then bad:=jsonb_set(c,'{oils}',(c->'oils')||jsonb_build_array(jsonb_build_object('id','test-o2','asset','test-a','oil','زيت المحرك','qty',3,'meter',10,'date',d,'interval',100,'cost',12,'nextDate',d-1)));expected:='CENTRAL_OIL_INVALID';
 else bad:=jsonb_set(jsonb_set(jsonb_set(c,'{parts,0,compat}','"سيارة خدمة"'),'{parts,0,qty}','2'),'{moves}',(c->'moves')||jsonb_build_array(jsonb_build_object('id','test-i2','part','test-p','kind','صرف','work','test-w','qty',1,'cost',4,'date',d)));expected:='CENTRAL_INVENTORY_INVALID';
 end if;
 begin
 perform public.portfleet_save(rev+3,bad);
 raise exception 'INVALID_SAVE_ACCEPTED: %',x;
 exception when invalid_parameter_value then if sqlerrm<>expected then raise;end if;
 end;
 end loop;
 execute 'reset role';
 if (select count(*) from portfleet_guard.central_commit where owner_id=u and revision>rev)<>3 then raise exception 'COMMIT_AUDIT_COUNT';end if;
 if not exists(select 1 from public.portfleet_state where owner_id=u and revision=rev+3 and snapshot=c) then raise exception 'FAILED_WRITE_NOT_ROLLED_BACK';end if;
 if (select count(*) from portfleet_v2.verify_owner(u) where exact_match)<>12 then raise exception 'PROJECTION_MISMATCH';end if;
 raise exception 'ROLLBACK_CENTRAL_TEST' using errcode='PZ001';
 exception when sqlstate 'PZ001' then if sqlerrm<>'ROLLBACK_CENTRAL_TEST' then raise;end if;
 end;
 if not exists(select 1 from public.portfleet_state where owner_id=u and revision=rev and snapshot=s) or exists(select 1 from portfleet_guard.central_commit where owner_id=u and revision>rev) then raise exception 'TEST_DATA_REMAINS';end if;
end $test$;
select 'PASS' as central_transaction_rehearsal;

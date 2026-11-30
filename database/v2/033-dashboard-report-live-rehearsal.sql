-- Live rollback-only rehearsal; requires empty operational workspace.
do $test$
declare u uuid; rev bigint; s jsonb; a jsonb; b jsonb; bad jsonb;
 d date:=(now() at time zone 'Asia/Damascus')::date; r record; n bigint; j jsonb;
begin
 select owner_id,revision,snapshot into strict u,rev,s from public.portfleet_state;
 if exists(select 1 from unnest(array['assets','staff','requests','assignments','cranes','fuel','work','plans','parts','moves','oils']) t(k) where jsonb_array_length(s->t.k)>0) then raise exception 'EMPTY_WORKSPACE_REQUIRED';end if;
 a:=jsonb_set(jsonb_set(jsonb_set(jsonb_set(s,
 '{assets}','[{"id":"cost-a","code":"COST-A","type":"رافعة","meter":0,"tank":100,"status":"صيانة","safe":"لا"}]'::jsonb),
 '{parts}','[{"id":"cost-p","code":"COST-P","name":"Test part","qty":5,"min":0,"cost":4,"compat":"رافعة"}]'::jsonb),
 '{fuel}',jsonb_build_array(jsonb_build_object('id','cost-f','kind','استلام','asset','','qty',100,'meter',0,'date',d-1))),
 '{work}',jsonb_build_array(jsonb_build_object('id','cost-w','asset','cost-a','status','معتمد','cost',25,'date',d)));
 b:=jsonb_set(jsonb_set(jsonb_set(jsonb_set(jsonb_set(a,'{parts,0,qty}','3'),
 '{assets,0,meter}','10'),'{moves}',jsonb_build_array(jsonb_build_object('id','cost-i','part','cost-p','kind','صرف','work','cost-w','qty',2,'cost',4,'date',d))),
 '{fuel}',(a->'fuel')||jsonb_build_array(jsonb_build_object('id','cost-fi','kind','صرف','asset','cost-a','qty',20,'meter',10,'date',d,'unitCost',3),jsonb_build_object('id','cost-fu','kind','صرف','asset','cost-a','qty',10,'meter',10,'date',d))),
 '{oils}',jsonb_build_array(jsonb_build_object('id','cost-o','asset','cost-a','oil','زيت المحرك','qty',3,'meter',10,'date',d,'interval',100,'cost',12,'nextDate',d+1)));
 begin
 perform set_config('request.jwt.claim.sub',u::text,true);
 perform set_config('request.jwt.claims',jsonb_build_object('sub',u,'role','authenticated')::text,true);
 execute 'set local role authenticated';
 if public.portfleet_save(rev,a)<>rev+1 then raise exception 'OPENING_FAILED';end if;
 if public.portfleet_save(rev+1,b)<>rev+2 then raise exception 'COMBINED_SAVE_FAILED';end if;
 j:=public.portfleet_dashboard_report('today');
 if j->>'revision'<>(rev+2)::text or (j#>>'{assets,total}')::int<>1 or (j#>>'{work,open}')::int<>1 or (j->>'fuel_balance')::numeric<>70 or (j#>>'{cost,recorded_subtotal}')::numeric<>105 or (j#>>'{cost,unpriced_fuel_litres}')::numeric<>10 or (j#>>'{oil,near}')::int<>1 then raise exception 'DASHBOARD_TOTAL_MISMATCH';end if;
 if public.portfleet_dashboard_report('month')->>'period'<>'month' or public.portfleet_dashboard_report('all')->>'period'<>'all' then raise exception 'PERIOD_MISMATCH';end if;
 begin perform public.portfleet_dashboard_report('invalid');raise exception 'INVALID_PERIOD_ACCEPTED';
 exception when invalid_parameter_value then null;end;
 perform set_config('request.jwt.claim.sub','ffffffff-ffff-4fff-8fff-ffffffffffff',true);
 perform set_config('request.jwt.claims','{"sub":"ffffffff-ffff-4fff-8fff-ffffffffffff","role":"authenticated"}',true);
 begin perform public.portfleet_dashboard_report('today');raise exception 'UNAUTHORISED_REPORT_ALLOWED';
 exception when insufficient_privilege then if sqlerrm<>'OWNER_REQUIRED' then raise;end if;end;
 perform set_config('request.jwt.claim.sub',u::text,true);
 perform set_config('request.jwt.claims',jsonb_build_object('sub',u,'role','authenticated')::text,true);
 execute 'reset role';
 select * into strict r from portfleet_v2.asset_direct_cost_report(u,d,d);
 if r.fuel_litres<>30 or r.unpriced_fuel_litres<>10 or r.priced_fuel_cost<>60 or r.parts_cost<>8 or r.work_cost<>25 or r.oil_cost<>12 or r.recorded_cost_subtotal<>105 or r.all_fuel_priced or r.source_revision<>rev+2 then raise exception 'COST_TOTAL_MISMATCH';end if;
 select * into strict r from portfleet_v2.asset_direct_cost_report(u,d-1,d-1);
 if r.recorded_cost_subtotal<>0 or r.fuel_litres<>0 then raise exception 'DATE_FILTER_OR_RECEIPT_DOUBLE_COUNT';end if;
 select * into strict r from portfleet_v2.oil_service_schedule(u,d);
 if r.service_state<>'قريب' or r.next_meter<>110 or r.remaining_units<>100 or r.next_date<>d+1 then raise exception 'OIL_SCHEDULE_MISMATCH';end if;
 select * into strict r from portfleet_v2.oil_service_schedule(u,d+1);
 if r.service_state<>'مستحق' then raise exception 'OIL_DUE_DATE_FAILED';end if;
 execute 'set local role authenticated';
 bad:=jsonb_set(b,'{oils}',(b->'oils')||jsonb_build_array(jsonb_build_object('id','cost-old','asset','cost-a','oil','زيت المحرك','qty',3,'meter',9,'date',d-1,'interval',100,'cost',12)));
 begin perform public.portfleet_save(rev+2,bad);raise exception 'OIL_REGRESSION_ACCEPTED';
 exception when invalid_parameter_value then if sqlerrm<>'CENTRAL_OIL_SEQUENCE_INVALID' then raise;end if;end;
 bad:=jsonb_set(b,'{fuel}',(b->'fuel')||jsonb_build_array(jsonb_build_object('id','cost-neg','kind','صرف','asset','cost-a','qty',1,'meter',10,'date',d,'unitCost',-1)));
 begin perform public.portfleet_save(rev+2,bad);raise exception 'NEGATIVE_PRICE_ACCEPTED';
 exception when invalid_parameter_value then if sqlerrm<>'CENTRAL_FUEL_PRICE_INVALID' then raise;end if;end;
 begin perform portfleet_v2.asset_direct_cost_report(u,d,d);raise exception 'DIRECT_REPORT_ACCESS_ALLOWED';
 exception when insufficient_privilege then null;end;
 execute 'reset role';
 if (select count(*) from portfleet_v2.verify_owner(u) where exact_match)<>12 then raise exception 'PROJECTION_MISMATCH';end if;
 if (select count(*) from portfleet_guard.central_commit where owner_id=u and revision>rev)<>2 then raise exception 'AUDIT_COUNT';end if;
 raise exception 'ROLLBACK_COST_TEST' using errcode='PZ001';
 exception when sqlstate 'PZ001' then if sqlerrm<>'ROLLBACK_COST_TEST' then raise;end if;
 end;
 if not exists(select 1 from public.portfleet_state where owner_id=u and revision=rev and snapshot=s) or exists(select 1 from portfleet_guard.central_commit where owner_id=u and revision>rev) then raise exception 'TEST_DATA_REMAINS';end if;
end $test$;
select 'PASS' as dashboard_report_rehearsal;

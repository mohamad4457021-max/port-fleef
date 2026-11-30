-- Test body only. Run after both staged SQL files in the SAME rollback transaction.
create temp table pf_native_results(name text,passed boolean) on commit drop;
do $test$
declare u uuid;r bigint;d date:=(now() at time zone 'Asia/Damascus')::date; cmd record; old_p jsonb; report jsonb; page jsonb; manifest jsonb;
 fuel_op uuid:='00000000-0000-4000-8000-000000000001'; request_op uuid:='00000000-0000-4000-8000-000000000007'; assignment_op uuid:='00000000-0000-4000-8000-00000000000b'; next_rev bigint;
begin
 select owner_id,revision into strict u,r from public.portfleet_state for update;
 if r<>7 or portfleet_v2.write_authority(u)<>'v1' or exists(select 1 from portfleet_v2.verify_owner(u) where section<>'audit' and source_count<>0) then raise exception 'BASELINE_CHANGED';end if;
 insert into portfleet_v2.native_workspace(owner_id,revision,checkpoint_revision,enabled) values(u,r,r,true);
 insert into portfleet_v2.assets(owner_id,record_id,source_position,payload,code,kind,meter,tank,status,safe)
 select u,id,n,jsonb_build_object('id',id,'code',id,'type',kind,'meter',100,'tank',100,'status',status,'safe',safe),id,kind,100,100,status,safe from (values ('qa-crane',1,'رافعة','جاهزة','نعم'),('qa-car',2,'سيارة خدمة','جاهزة','نعم'),('qa-dedicated',3,'سيارة مخصصة','جاهزة','نعم'),('qa-repair',4,'رافعة','صيانة','لا')) x(id,n,kind,status,safe);
 insert into portfleet_v2.staff(owner_id,record_id,source_position,payload,code,name,expiry)
 select u,id,n,jsonb_build_object('id',id,'code',id,'name',id,'role',role,'qual',qual,'expiry',d+365),id,id,d+365 from (values ('qa-driver',1,'سائق','سيارة خدمة'),('qa-operator',2,'مشغل','رافعة')) x(id,n,role,qual);
 insert into portfleet_v2.parts values(u,'qa-part',1,jsonb_build_object('id','qa-part','code','qa-part','name','Test','compat','رافعة','qty',0,'min',1,'cost',10),'qa-part','Test',0,1,10);
 insert into portfleet_v2.work values(u,'qa-work',1,jsonb_build_object('id','qa-work','asset','qa-repair','date',d,'status','معتمد','cost',0),'qa-repair',null,d,'معتمد',0);
 for cmd in select * from (values
 (1,'fuel.post',jsonb_build_object('kind','استلام','asset','','date',d,'qty',100,'meter',0,'note','Test')),
 (2,'fuel.post',jsonb_build_object('kind','صرف','asset','qa-car','date',d,'qty',20,'meter',110,'note','Test','unitCost',2)),
 (3,'inventory.post',jsonb_build_object('kind','استلام','part','qa-part','work','','qty',10,'ref','Test','date',d)),
 (4,'inventory.post',jsonb_build_object('kind','صرف','part','qa-part','work','qa-work','qty',3,'ref','Test','date',d)),
 (5,'oil.post',jsonb_build_object('asset','qa-crane','oil','زيت المحرك','date',d,'meter',110,'qty',2,'interval',200,'cost',20,'ref','Test')),
 (6,'crane.post',jsonb_build_object('asset','qa-crane','operator','qa-operator','date',d,'shift','أ','work',6,'wait',1,'down',1,'tons',30,'fuel',15)),
 (7,'request.new',jsonb_build_object('dept','Test','purpose','Test','start',d::text||'T10:00','end',d::text||'T11:00')),
 (8,'request.approve',jsonb_build_object('id',request_op::text,'asset','qa-car','driver','qa-driver')),
 (9,'request.dispatch',jsonb_build_object('id',request_op::text,'startMeter',115)),
 (10,'request.return',jsonb_build_object('id',request_op::text,'endMeter',125)),
 (11,'assignment.new',jsonb_build_object('asset','qa-dedicated','holder','Test','decision','Test','date',d,'quota',10)),
 (12,'assignment.end',jsonb_build_object('id',assignment_op::text,'returned',d))
 ) x(n,action,args) order by n loop
  next_rev:=portfleet_v2.native_apply(u,u,('00000000-0000-4000-8000-'||lpad(to_hex(cmd.n),12,'0'))::uuid,r,cmd.action,cmd.args);
  if next_rev<>r+1 then raise exception 'BAD_REVISION:%',cmd.n;end if;
  r:=next_rev;insert into pg_temp.pf_native_results values(cmd.action||':'||cmd.n,true);
 end loop;
 if (select sum(case when kind='استلام' then qty else -qty end) from portfleet_v2.fuel where owner_id=u)<>80 or (select qty from portfleet_v2.parts where owner_id=u and record_id='qa-part')<>7 or (select sum(qty*unit_cost) from portfleet_v2.moves where owner_id=u and kind='صرف')<>30 or (select meter from portfleet_v2.assets where owner_id=u and record_id='qa-car')<>125 or (select status from portfleet_v2.requests where owner_id=u and record_id=request_op::text)<>'مغلق' or (select returned_on from portfleet_v2.assignments where owner_id=u and record_id=assignment_op::text)<>d then raise exception 'ACCOUNTING_OR_STATE_MISMATCH';end if;
 insert into pg_temp.pf_native_results values('balances and lifecycle',true);
 old_p:=jsonb_build_object('kind','استلام','asset','','date',d,'qty',100,'meter',0,'note','Test');
 if portfleet_v2.native_apply(u,u,fuel_op,7,'fuel.post',old_p)<>8 then raise exception 'RETRY_FAILED';end if;
 insert into pg_temp.pf_native_results values('exact retry after 11 later commits',true);
 for cmd in select * from (values
 ('negative fuel','fuel.post',jsonb_build_object('kind','صرف','asset','qa-car','date',d,'qty',90,'meter',125,'note','Test')),
 ('negative stock','inventory.post',jsonb_build_object('kind','صرف','part','qa-part','work','qa-work','qty',8,'ref','Test','date',d)),
 ('oil regression','oil.post',jsonb_build_object('asset','qa-crane','oil','زيت المحرك','date',d,'meter',100,'qty',2,'interval',200,'cost',20,'ref','Test')),
 ('duplicate crane shift','crane.post',jsonb_build_object('asset','qa-crane','operator','qa-operator','date',d,'shift','أ','work',6,'wait',1,'down',1,'tons',30,'fuel',15)),
 ('closed request','request.dispatch',jsonb_build_object('id',request_op::text,'startMeter',125)),
 ('closed assignment','assignment.end',jsonb_build_object('id',assignment_op::text,'returned',d)),
 ('unrecognized command','arbitrary.patch','{}'::jsonb),
 ('unexpected field','fuel.post',old_p||'{"extra":1}'::jsonb)
 ) x(label,action,args) loop
  begin perform portfleet_v2.native_apply(u,u,'00000000-0000-4000-8000-000000000099',r,cmd.action,cmd.args);raise exception 'INVALID_COMMAND_ACCEPTED:%',cmd.label;
  exception when invalid_parameter_value then insert into pg_temp.pf_native_results values(cmd.label,true);end;
 end loop;
 begin perform portfleet_v2.native_apply(u,u,fuel_op,7,'fuel.post',old_p||'{"qty":101}'::jsonb);raise exception 'OPERATION_ID_REUSE_ACCEPTED';exception when invalid_parameter_value then insert into pg_temp.pf_native_results values('operation id payload reuse rejected',true);end;
 begin perform portfleet_v2.native_apply(u,u,'00000000-0000-4000-8000-000000000099',7,'fuel.post',old_p);raise exception 'STALE_ACCEPTED';exception when serialization_failure then insert into pg_temp.pf_native_results values('stale revision rejected',true);end;
 begin perform portfleet_v2.native_apply(u,'00000000-0000-4000-8000-000000000098','00000000-0000-4000-8000-000000000099',r,'fuel.post',old_p);raise exception 'NON_OWNER_ACCEPTED';exception when insufficient_privilege then insert into pg_temp.pf_native_results values('non-owner rejected by core',true);end;
 begin update public.portfleet_state set revision=revision+1 where owner_id=u;raise exception 'LEGACY_WRITE_ACCEPTED';exception when sqlstate '55000' then insert into pg_temp.pf_native_results values('legacy writer blocked',true);end;
 begin update portfleet_v2.native_receipt set action='changed' where owner_id=u;raise exception 'RECEIPT_MUTATION_ACCEPTED';exception when insufficient_privilege then insert into pg_temp.pf_native_results values('immutable receipts',true);end;
 report:=portfleet_v2.native_dashboard_report(u,'all');
 if (report->>'revision')::bigint<>r or (report->>'fuel_balance')::numeric<>80 or (report#>>'{parts,stock_value}')::numeric<>70 or (report#>>'{cost,recorded_subtotal}')::numeric<>90 or (report#>>'{cranes,tonnes}')::numeric<>30 then raise exception 'REPORT_MISMATCH';end if;
 insert into pg_temp.pf_native_results values('native financial report',true);
 manifest:=portfleet_v2.native_manifest(u);
 if (manifest->>'revision')::bigint<>r or (manifest#>>'{counts,assets}')::int<>4 or (manifest#>>'{counts,fuel}')::int<>2 then raise exception 'MANIFEST_MISMATCH';end if;
 insert into pg_temp.pf_native_results values('native manifest',true);
 page:=portfleet_v2.native_page(u,r,'assets',0,2);
 if jsonb_array_length(page->'rows')<>2 or (page->>'next_after')::int<>2 or jsonb_array_length(portfleet_v2.native_page(u,r,'assets',2,2)->'rows')<>2 then raise exception 'PAGING_FAILED';end if;
 insert into pg_temp.pf_native_results values('native paginated read',true);
 begin perform portfleet_v2.native_page(u,7,'assets',0,2);raise exception 'STALE_PAGE_ACCEPTED';exception when serialization_failure then insert into pg_temp.pf_native_results values('stale page rejected',true);end;
 page:=portfleet_v2.native_activity(u,r,0,250);
 if jsonb_array_length(page->'rows')<>12 then raise exception 'ACTIVITY_MISMATCH';end if;
 insert into pg_temp.pf_native_results values('activity paging',true);
 begin perform portfleet_v2.require_current_projection(u);raise exception 'LEGACY_READ_ACCEPTED';exception when sqlstate '55000' then insert into pg_temp.pf_native_results values('legacy projection read blocked',true);end;
 if (select revision from portfleet_v2.native_workspace where owner_id=u)<>19 or (select count(*) from portfleet_v2.native_receipt where owner_id=u)<>12 or (select revision from public.portfleet_state where owner_id=u)<>7 or (select count(*) from portfleet_v2.fuel where owner_id=u)<>2 or (select count(*) from portfleet_v2.moves where owner_id=u)<>2 then raise exception 'FINAL_STATE_FAILED';end if;
 insert into pg_temp.pf_native_results values('no duplicate rows or legacy writes',true);
end $test$;
select count(*) tests,bool_and(passed) all_passed,array_agg(name order by name) checks from pg_temp.pf_native_results;

-- Run after native-record-engine.test.sql in the SAME rollback transaction.
create temp table pf_native_extra(name text,passed boolean) on commit drop;
do $test$
declare u uuid;r bigint;d date:=(now() at time zone 'Asia/Damascus')::date; cmd record; asset_id text:='00000000-0000-4000-8000-000000000101'; staff_id text:='00000000-0000-4000-8000-000000000102'; part_id text:='00000000-0000-4000-8000-000000000103'; plan_id text:='00000000-0000-4000-8000-000000000104'; work_id text:='00000000-0000-4000-8000-000000000105'; asset_args jsonb; staff_args jsonb; rev bigint;
begin
 select owner_id,revision into strict u,r from portfleet_v2.native_workspace where enabled;
 if r<>19 then raise exception 'TEST_BASELINE_CHANGED';end if;
 asset_args:=jsonb_build_object('code','QA١٠١','type','رافعة','model','Test','meter',100,'tank',100,'ref',0,'status','جاهزة','safe','نعم');
 staff_args:=jsonb_build_object('code','QA102','name','Test','role','مشغل','qual','رافعة','expiry',d+365);
 for cmd in select * from (values
 (101,'asset.new',asset_args),
 (102,'staff.new',staff_args),
 (103,'part.new',jsonb_build_object('code','QA103','name','Test','compat','رافعة','min',1,'cost',10)),
 (104,'plan.new',jsonb_build_object('asset',asset_id,'title','Test','interval',100,'last',100,'due','')),
 (105,'work.new',jsonb_build_object('asset',asset_id,'date',d,'kind','وقائية','fault','Test','plan',plan_id)),
 (106,'work.advance',jsonb_build_object('id',work_id,'note','diagnose')),
 (107,'work.advance',jsonb_build_object('id',work_id,'note','approve')),
 (108,'work.advance',jsonb_build_object('id',work_id,'note','repair')),
 (109,'work.advance',jsonb_build_object('id',work_id,'note','test','cost',25)),
 (110,'work.advance',jsonb_build_object('id',work_id,'note','pass','passed','نعم')),
 (111,'asset.edit',asset_args||jsonb_build_object('id',asset_id,'meter',120)),
 (112,'staff.edit',staff_args||jsonb_build_object('id',staff_id,'name','Updated')),
 (113,'inventory.post',jsonb_build_object('kind','استلام','part',part_id,'work','','qty',10,'ref','Test','date',d)),
 (114,'part.replace',jsonb_build_object('asset',asset_id,'part',part_id,'qty',2,'ref','Test')),
 (115,'record.delete',jsonb_build_object('section','moves','id','00000000-0000-4000-8000-000000000114','reason','Correction')),
 (116,'record.delete',jsonb_build_object('section','work','id','00000000-0000-4000-8000-000000000114:work','reason','Correction')),
 (117,'record.delete',jsonb_build_object('section','staff','id',staff_id,'reason','Correction'))
 ) x(n,action,args) order by n loop
  rev:=portfleet_v2.native_apply(u,u,('00000000-0000-4000-8000-'||lpad(cmd.n::text,12,'0'))::uuid,r,cmd.action,cmd.args);
  if rev<>r+1 then raise exception 'REVISION_FAILED:%',cmd.n;end if;
  r:=rev;insert into pg_temp.pf_native_extra values(cmd.action||':'||cmd.n,true);
 end loop;
 if (select qty from portfleet_v2.parts where owner_id=u and record_id=part_id)<>10 or (select meter from portfleet_v2.assets where owner_id=u and record_id=asset_id)<>120 or (select status from portfleet_v2.assets where owner_id=u and record_id=asset_id)<>'جاهزة' or (select cost from portfleet_v2.work where owner_id=u and record_id=work_id)<>25 or (select last_meter from portfleet_v2.plans where owner_id=u and record_id=plan_id)<>100 or (select count(*) from portfleet_v2.native_deleted where owner_id=u)<>3 then raise exception 'STATE_MISMATCH';end if;
 insert into pg_temp.pf_native_extra values('maintenance cost, stock reversal and audit',true);
 for cmd in select * from (values
 ('duplicate normalized asset','asset.new',asset_args||'{"code":"qa101"}'),
 ('meter regression','asset.edit',asset_args||jsonb_build_object('id',asset_id,'meter',119)),
 ('linked asset delete','record.delete',jsonb_build_object('section','assets','id',asset_id,'reason','Test')),
 ('linked plan delete','record.delete',jsonb_build_object('section','plans','id',plan_id,'reason','Test')),
 ('stock delete','record.delete',jsonb_build_object('section','parts','id',part_id,'reason','Test')),
 ('negative fuel reversal','record.delete',jsonb_build_object('section','fuel','id','00000000-0000-4000-8000-000000000001','reason','Test')),
 ('bad replacement','part.replace',jsonb_build_object('asset','qa-car','part',part_id,'qty',1,'ref','Test')),
 ('closed maintenance','work.advance',jsonb_build_object('id',work_id,'note','Test')),
 ('plan meter too high','plan.new',jsonb_build_object('asset',asset_id,'title','Test','interval',100,'last',121))
 ) x(label,action,args) loop
  begin perform portfleet_v2.native_apply(u,u,'00000000-0000-4000-8000-000000000199',r,cmd.action,cmd.args);raise exception 'INVALID_ACCEPTED:%',cmd.label;
  exception when invalid_parameter_value then insert into pg_temp.pf_native_extra values(cmd.label,true);end;
 end loop;
 if (select revision from portfleet_v2.native_workspace where owner_id=u)<>r or (select count(*) from portfleet_v2.native_deleted where owner_id=u)<>3 then raise exception 'FAILED_WRITE_COMMITTED';end if;
 insert into pg_temp.pf_native_extra values('invalid commands atomic rollback',true);
end $test$;
set constraints all immediate;
select count(*) tests,bool_and(passed) all_passed,array_agg(name order by name) checks from pg_temp.pf_native_extra;

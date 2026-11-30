-- Rollback-only pressure fixture. Run after native engine/read/cutover scripts.
-- Generate ten typed operational rows per group before enabling a TEST workspace.
-- This is NOT a production migration or an authenticated concurrency test.
create temp table pf_pressure(n_groups int) on commit drop;
-- Insert the chosen size before the DO block, or replace the default below.
insert into pf_pressure values(2500);
create temp table pf_pressure_results(stage text,ms numeric,detail jsonb) on commit drop;
do $test$
declare u uuid;r bigint;g int;d date:=(now() at time zone 'Asia/Damascus')::date;t timestamptz;v jsonb;ms numeric;expected bigint;op uuid;args jsonb;accepted int:=0;rejected int:=0;total bigint;bytes bigint;
begin
 select owner_id,revision into strict u,r from public.portfleet_state for update;
 select n_groups into strict g from pg_temp.pf_pressure;
 if g not in (2500,5000) or r<>7 or portfleet_v2.write_authority(u)<>'v1' or exists(select 1 from portfleet_v2.verify_owner(u) where section<>'audit' and source_count<>0) then raise exception 'LAB_BASELINE_CHANGED';end if;
 t:=clock_timestamp();
 insert into portfleet_v2.assets(owner_id,record_id,source_position,payload,code,kind,meter,tank,status,safe)
 select u,id,(i-1)*3+j,jsonb_build_object('id',id,'code',id,'type',k,'model','Lab','meter',100,'tank',100,'status','جاهزة','safe','نعم'),id,k,100,100,'جاهزة','نعم'
 from generate_series(1,g) i cross join (values (1,'رافعة','cr'),(2,'سيارة خدمة','sv'),(3,'سيارة مخصصة','dd')) x(j,k,p) cross join lateral (select 'lab-'||p||'-'||i id) a;
 insert into portfleet_v2.staff(owner_id,record_id,source_position,payload,code,name,expiry)
 select u,'lab-st-'||i,i,jsonb_build_object('id','lab-st-'||i,'code','lab-st-'||i,'name','Lab','role','مشغل','qual','رافعة','expiry',d+365),'lab-st-'||i,'Lab',d+365 from generate_series(1,g) i;
 insert into portfleet_v2.parts(owner_id,record_id,source_position,payload,code,name,qty,min_qty,unit_cost)
 select u,'lab-pt-'||i,i,jsonb_build_object('id','lab-pt-'||i,'code','lab-pt-'||i,'name','Lab','compat','رافعة','qty',0,'min',1,'cost',10),'lab-pt-'||i,'Lab',0,1,10 from generate_series(1,g) i;
 insert into portfleet_v2.requests(owner_id,record_id,source_position,payload,asset_id,driver_id,status,start_at,end_at)
 select u,'lab-rq-'||i,i,jsonb_build_object('id','lab-rq-'||i,'dept','Lab','purpose','Lab','start',d::text||'T10:00','end',d::text||'T11:00','status','معلق'),null,null,'معلق',d+time '10:00',d+time '11:00' from generate_series(1,g) i;
 insert into portfleet_v2.assignments(owner_id,record_id,source_position,payload,asset_id,assigned_on,returned_on,quota)
 select u,'lab-as-'||i,i,jsonb_build_object('id','lab-as-'||i,'asset','lab-dd-'||i,'holder','Lab','decision','Lab','date',d,'quota',10,'returned',''),'lab-dd-'||i,d,null,10 from generate_series(1,g) i;
 insert into portfleet_v2.cranes(owner_id,record_id,source_position,payload,asset_id,operator_id,shift_date,shift,work_hours,wait_hours,down_hours,tonnes,fuel_litres)
 select u,'lab-sh-'||i,i,jsonb_build_object('id','lab-sh-'||i,'asset','lab-cr-'||i,'operator','lab-st-'||i,'date',d,'shift','أ','work',6,'wait',1,'down',1,'tons',30,'fuel',10),'lab-cr-'||i,'lab-st-'||i,d,'أ',6,1,1,30,10 from generate_series(1,g) i;
 insert into portfleet_v2.fuel(owner_id,record_id,source_position,payload,asset_id,movement_date,kind,qty,meter)
 select u,'lab-fu-'||i,i,jsonb_build_object('id','lab-fu-'||i,'kind','استلام','asset','','date',d,'qty',100,'meter',0,'note','Lab'),null,d,'استلام',100,0 from generate_series(1,g) i;
 insert into portfleet_v2.oils(owner_id,record_id,source_position,payload,asset_id,oil_type,changed_on,meter,qty,interval_units,cost)
 select u,'lab-oi-'||i,i,jsonb_build_object('id','lab-oi-'||i,'asset','lab-cr-'||i,'oil','زيت المحرك','date',d,'meter',100,'qty',2,'interval',200,'cost',20,'ref','Lab','nextDate',''),'lab-cr-'||i,'زيت المحرك',d,100,2,200,20 from generate_series(1,g) i;
 ms:=round(extract(epoch from clock_timestamp()-t)*1000,2);
 insert into portfleet_v2.native_workspace(owner_id,revision,checkpoint_revision,enabled,metadata) values(u,r,r,true,'{"version":1}');
 v:=portfleet_v2.native_manifest(u);
 select sum(value::bigint) into total from jsonb_each_text(v->'counts') where key<>'audit';
 if total<>g*10 then raise exception 'PRESSURE_COUNT';end if;
 select sum(octet_length(payload::text)) into bytes from (
 select payload from portfleet_v2.assets where owner_id=u union all select payload from portfleet_v2.staff where owner_id=u union all select payload from portfleet_v2.parts where owner_id=u union all select payload from portfleet_v2.requests where owner_id=u union all select payload from portfleet_v2.assignments where owner_id=u union all select payload from portfleet_v2.cranes where owner_id=u union all select payload from portfleet_v2.fuel where owner_id=u union all select payload from portfleet_v2.oils where owner_id=u) p;
 insert into pg_temp.pf_pressure_results values('seed',ms,jsonb_build_object('business_rows',total,'payload_bytes',bytes));
 t:=clock_timestamp();v:=portfleet_v2.native_dashboard_report(u,'all');ms:=round(extract(epoch from clock_timestamp()-t)*1000,2);
 if (v->>'fuel_balance')::numeric<>g*100 or (v#>>'{cost,recorded_subtotal}')::numeric<>g*20 or (v#>>'{cranes,tonnes}')::numeric<>g*30 then raise exception 'PRESSURE_REPORT';end if;
 insert into pg_temp.pf_pressure_results values('dashboard',ms,jsonb_build_object('fuel_balance',v->'fuel_balance','total_cost',v#>'{cost,recorded_subtotal}'));
 t:=clock_timestamp();v:=portfleet_v2.native_page(u,r,'assets',0,250);ms:=round(extract(epoch from clock_timestamp()-t)*1000,2);
 if jsonb_array_length(v->'rows')<>250 then raise exception 'PRESSURE_PAGE';end if;
 insert into pg_temp.pf_pressure_results values('page_250',ms,jsonb_build_object('response_bytes',octet_length(v::text)));
 t:=clock_timestamp();args:=jsonb_build_object('kind','صرف','asset','lab-sv-1','date',d,'qty',20,'meter',110,'note','Lab','unitCost',2);
 op:='00000000-0000-4000-8000-000000000901';
 if portfleet_v2.native_apply(u,u,op,r,'fuel.post',args)<>r+1 then raise exception 'PRESSURE_WRITE';end if;
 ms:=round(extract(epoch from clock_timestamp()-t)*1000,2);
 insert into pg_temp.pf_pressure_results values('fuel_post',ms,jsonb_build_object('affected_rows',2,'command_bytes',octet_length(args::text)));
 if portfleet_v2.native_apply(u,u,op,r,'fuel.post',args)<>r+1 then raise exception 'PRESSURE_RETRY';end if;
 r:=r+1;expected:=r;
 t:=clock_timestamp();
 for i in 1..50 loop
  op:=('00000000-0000-4000-8000-'||lpad((1000+i)::text,12,'0'))::uuid;
  args:=jsonb_build_object('dept','Lab','purpose','Concurrent revision test '||i,'start',d::text||'T12:00','end',d::text||'T13:00');
  begin perform portfleet_v2.native_apply(u,u,op,expected,'request.new',args);accepted:=accepted+1;
  exception when serialization_failure then rejected:=rejected+1;end;
 end loop;
 ms:=round(extract(epoch from clock_timestamp()-t)*1000,2);
 if accepted<>1 or rejected<>49 then raise exception 'CONFLICT_GUARD_FAILED';end if;
 insert into pg_temp.pf_pressure_results values('same_revision_50_serial',ms,jsonb_build_object('accepted',accepted,'conflict_rejected',rejected));
 t:=clock_timestamp();
 for i in 2..50 loop
  op:=('00000000-0000-4000-8000-'||lpad((1000+i)::text,12,'0'))::uuid;
  args:=jsonb_build_object('dept','Lab','purpose','Concurrent revision test '||i,'start',d::text||'T12:00','end',d::text||'T13:00');
  r:=portfleet_v2.native_apply(u,u,op,expected+i-1,'request.new',args);
 end loop;
 ms:=round(extract(epoch from clock_timestamp()-t)*1000,2);
 insert into pg_temp.pf_pressure_results values('rebase_49_serial',ms,jsonb_build_object('accepted',49));
 v:=portfleet_v2.native_changes(u,7,r,0,250);
 if jsonb_array_length(v->'rows')<>52 or (select count(*) from portfleet_v2.native_receipt where owner_id=u)<>51 or (select count(*) from portfleet_v2.requests where owner_id=u)<>g+50 or (select revision from public.portfleet_state where owner_id=u)<>7 or (select meter from portfleet_v2.assets where owner_id=u and record_id='lab-sv-1')<>110 then raise exception 'PRESSURE_FINAL_STATE';end if;
 v:=portfleet_v2.native_dashboard_report(u,'all');
 if (v->>'fuel_balance')::numeric<>g*100-20 or (v#>>'{cost,recorded_subtotal}')::numeric<>g*20+40 then raise exception 'PRESSURE_ACCOUNTING_FINAL';end if;
 insert into pg_temp.pf_pressure_results values('final_validation',null,jsonb_build_object('receipts',51,'change_rows',52,'requests',g+50,'fuel_balance',v->'fuel_balance','total_cost',v#>'{cost,recorded_subtotal}','legacy_revision',7));
end $test$;
select * from pg_temp.pf_pressure_results;

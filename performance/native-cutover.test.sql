
create temp table pf_cutover_tests(name text primary key) on commit drop;
do $test$
declare u uuid;r bigint;s jsonb;v jsonb;h text;d date:=(now() at time zone 'Asia/Damascus')::date; op uuid:='00000000-0000-4000-8000-000000000301'; p jsonb; f jsonb; n bigint;
begin
 select owner_id,revision,snapshot into strict u,r,s from public.portfleet_state for update;
 if r<>7 or portfleet_v2.write_authority(u)<>'v1' or exists(select 1 from portfleet_v2.verify_owner(u) where section<>'audit' and source_count<>0) then raise exception 'BASELINE_CHANGED';end if;
 v:=s||jsonb_build_object('assets',jsonb_build_array(jsonb_build_object('id','cut-car','code','CUT01','type','سيارة خدمة','model','Test','meter',100,'tank',100,'safe','نعم','status','جاهزة')),
 'staff',jsonb_build_array(jsonb_build_object('id','cut-driver','code','CUT02','name','Test','role','سائق','qual','سيارة خدمة','expiry',d+365)),
 'parts',jsonb_build_array(jsonb_build_object('id','cut-part','code','CUT03','name','Test','compat','سيارة خدمة','qty',0,'min',1,'cost',10)));
 update public.portfleet_state set snapshot=v,revision=r+1 where owner_id=u;
 r:=r+1;h:=encode(sha256(convert_to(v::text,'UTF8')),'hex');
 if (select count(*) from portfleet_v2.verify_owner(u) where exact_match)<>12 then raise exception 'PARITY';end if;
 insert into pg_temp.pf_cutover_tests values('populated legacy checkpoint parity');
 begin perform portfleet_v2.native_activate(u,r-1,h);raise exception 'STALE_ACCEPTED';exception when serialization_failure then insert into pg_temp.pf_cutover_tests values('stale activation rejected');end;
 begin perform portfleet_v2.native_activate(u,r,repeat('0',64));raise exception 'BAD_DIGEST_ACCEPTED';exception when invalid_parameter_value then insert into pg_temp.pf_cutover_tests values('wrong digest rejected');end;
 if portfleet_v2.native_activate(u,r,h)<>r or (select snapshot_sha256 from portfleet_v2.native_checkpoint where owner_id=u)<>h then raise exception 'ACTIVATION_FAILED';end if;
 insert into pg_temp.pf_cutover_tests values('verified activation and checkpoint');
 if (portfleet_v2.native_manifest(u)#>>'{counts,assets}')::int<>1 or (portfleet_v2.native_manifest(u)#>>'{counts,staff}')::int<>1 or (portfleet_v2.native_manifest(u)#>>'{counts,parts}')::int<>1 or (portfleet_v2.native_page(u,r,'assets',0,250)->'rows') is distinct from v->'assets' then raise exception 'MIGRATION_LOSS';end if;
 insert into pg_temp.pf_cutover_tests values('migrated records unchanged');
 begin perform portfleet_v2.refresh_projection(u);raise exception 'REFRESH_ACCEPTED';exception when sqlstate '55000' then insert into pg_temp.pf_cutover_tests values('legacy rebuild blocked');end;
 begin perform portfleet_v2.set_write_authority(u,r,'v1');raise exception 'SWITCH_ACCEPTED';exception when sqlstate '55000' then insert into pg_temp.pf_cutover_tests values('legacy authority switch blocked');end;
 begin update public.portfleet_state set revision=revision+1 where owner_id=u;raise exception 'WRITE_ACCEPTED';exception when sqlstate '55000' then insert into pg_temp.pf_cutover_tests values('legacy write blocked');end;
 p:=jsonb_build_object('kind','استلام','asset','','date',d,'qty',100,'meter',0,'note','Test');
 if portfleet_v2.native_apply(u,u,op,r,'fuel.post',p)<>r+1 then raise exception 'NATIVE_WRITE';end if;
 if portfleet_v2.native_apply(u,u,op,r,'fuel.post',p)<>r+1 then raise exception 'RETRY';end if;
 if (select count(*) from portfleet_v2.native_change where owner_id=u)<>1 then raise exception 'DUPLICATE_FEED';end if;
 insert into pg_temp.pf_cutover_tests values('native write with exact retry');
 p:=jsonb_build_object('kind','صرف','asset','cut-car','date',d,'qty',20,'meter',110,'note','Test');
 if portfleet_v2.native_apply(u,u,'00000000-0000-4000-8000-000000000302',r+1,'fuel.post',p)<>r+2 then raise exception 'MULTIROW';end if;
 f:=portfleet_v2.native_changes(u,r,r+2,0,2);
 if jsonb_array_length(f->'rows')<>2 then raise exception 'FIRST_PAGE';end if;n:=(f->>'next_after')::bigint;
 f:=portfleet_v2.native_changes(u,r,r+2,n,2);
 if jsonb_array_length(f->'rows')<>1 or f#>>'{rows,0,section}'<>'assets' or (f#>>'{rows,0,payload,meter}')::int<>110 then raise exception 'SECOND_PAGE';end if;
 insert into pg_temp.pf_cutover_tests values('incremental pull two pages atomic multirow operation');
 begin perform portfleet_v2.native_changes(u,r,r+1,0,2);raise exception 'STALE_FEED_ACCEPTED';exception when serialization_failure then insert into pg_temp.pf_cutover_tests values('stale head rejected');end;
 if (select revision from public.portfleet_state where owner_id=u)<>r or (select snapshot from public.portfleet_state where owner_id=u)<>v or (portfleet_v2.native_dashboard_report(u,'all')->>'fuel_balance')::numeric<>80 then raise exception 'SOURCE_OR_ACCOUNTING';end if;
 insert into pg_temp.pf_cutover_tests values('single authority and correct accounting');
end $test$;
select count(*) tests,array_agg(name order by name) checks from pg_temp.pf_cutover_tests;

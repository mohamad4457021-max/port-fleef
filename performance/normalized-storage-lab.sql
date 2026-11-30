-- ISOLATED PROOF OF CONCEPT: no operational tables are read or changed.
-- Demonstrates row storage beyond the legacy JSON limit, not replacement of business rules.
begin;
set local statement_timeout='20s';
create temp table pf_lab_workspace(id integer primary key,revision bigint not null check(revision>0)) on commit drop;
create temp table pf_lab_rows(workspace integer not null references pf_lab_workspace(id), section text not null check(section in ('assets','staff','requests','assignments','cranes','fuel','work','plans','parts','moves','oils','audit')), id text not null, position bigint not null, payload jsonb not null check(jsonb_typeof(payload)='object' and payload->>'id'=id), primary key(workspace,section,id), unique(workspace,section,position)) on commit drop;
create temp table pf_lab_receipt(workspace integer not null references pf_lab_workspace(id), op text not null, expected bigint not null, section text not null,id text not null,payload jsonb not null,result_revision bigint not null,primary key(workspace,op)) on commit drop;
create function pg_temp.pf_lab_edit(w int,operation text,expected_rev bigint,sec text,rid text,new_payload jsonb) returns bigint language plpgsql set search_path='' as $f$
declare r bigint; prior record;
begin
 select revision into strict r from pg_temp.pf_lab_workspace where id=w for update;
 select * into prior from pg_temp.pf_lab_receipt where workspace=w and op=operation;
 if found then
  if prior.expected<>expected_rev or prior.section<>sec or prior.id<>rid or prior.payload is distinct from new_payload then raise exception 'OPERATION_ID_REUSE' using errcode='22023';end if;
  return prior.result_revision;
 end if;
 if r<>expected_rev then raise exception 'REVISION_CONFLICT' using errcode='40001';end if;
 if octet_length(new_payload::text)>65536 then raise exception 'ROW_TOO_LARGE' using errcode='22023';end if;
 update pg_temp.pf_lab_rows set payload=new_payload where workspace=w and section=sec and id=rid;
 if not found then raise exception 'ROW_NOT_FOUND' using errcode='22023';end if;
 update pg_temp.pf_lab_workspace set revision=r+1 where id=w;
 insert into pg_temp.pf_lab_receipt values(w,operation,expected_rev,sec,rid,new_payload,r+1);
 return r+1;
end $f$;
create temp table pf_lab_results(n int,aggregate_bytes bigint,insert_ms numeric,edit_ms numeric,page_ms numeric,rows_after bigint,checks_passed boolean) on commit drop;
do $test$ declare n int; t timestamptz; ins numeric; ed numeric; pg numeric; total bigint; cnt bigint; rows_in_page bigint; rev bigint; a jsonb; b jsonb; begin
foreach n in array array[25000,50000] loop
 insert into pg_temp.pf_lab_workspace values(n,1);
 t:=clock_timestamp();
 insert into pg_temp.pf_lab_rows
 select n,'assets','a'||i,i,jsonb_build_object('id','a'||i,'meter',100,'code','A'||i,'note',repeat('x',120)) from generate_series(1,n) i;
 ins:=extract(epoch from clock_timestamp()-t)*1000;
 select sum(octet_length(payload::text)),count(*) into total,cnt from pg_temp.pf_lab_rows where workspace=n;
 if cnt<>n or total<=2097152 then raise exception 'CAPACITY_TEST_FAILED';end if;
 select payload into strict a from pg_temp.pf_lab_rows where workspace=n and section='assets' and id='a14';
 b:=jsonb_set(a,'{meter}','101');t:=clock_timestamp();rev:=pg_temp.pf_lab_edit(n,'operation-1',1,'assets','a14',b);ed:=extract(epoch from clock_timestamp()-t)*1000;
 if rev<>2 or pg_temp.pf_lab_edit(n,'operation-1',1,'assets','a14',b)<>2 then raise exception 'RETRY_FAILED';end if;
 begin perform pg_temp.pf_lab_edit(n,'operation-2',1,'assets','a14',a);raise exception 'STALE_ACCEPTED';exception when serialization_failure then null;end;
 begin perform pg_temp.pf_lab_edit(n,'operation-1',1,'assets','a14',a);raise exception 'ID_REUSE_ACCEPTED';exception when invalid_parameter_value then null;end;
 t:=clock_timestamp();select count(*) into rows_in_page from (select id,payload from pg_temp.pf_lab_rows where workspace=n and section='assets' and position>n-250 order by position limit 250) p;pg:=extract(epoch from clock_timestamp()-t)*1000;
 select count(*) into cnt from pg_temp.pf_lab_rows where workspace=n;
 if cnt<>n or rows_in_page<>250 or (select count(*) from pg_temp.pf_lab_receipt where workspace=n)<>1 or (select revision from pg_temp.pf_lab_workspace where id=n)<>2 or (select payload from pg_temp.pf_lab_rows where workspace=n and section='assets' and id='a14')<>b then raise exception 'PARITY_FAILED';end if;
 insert into pg_temp.pf_lab_results values(n,total,ins,ed,pg,cnt,true);
end loop;end $test$;
select n,aggregate_bytes,round(insert_ms,2) insert_ms,round(edit_ms,2) edit_ms,round(page_ms,2) page_ms,rows_after,checks_passed from pg_temp.pf_lab_results order by n;
rollback;

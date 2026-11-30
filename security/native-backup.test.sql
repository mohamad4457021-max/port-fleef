-- Run ONLY after native-cutover.test.sql inside the same rollback transaction.
create temp table pf_security_results(name text primary key) on commit drop;
do $test$
declare u uuid;r bigint;m jsonb;h jsonb;c record;page jsonb;items jsonb;ofs bigint;cnt bigint;n bigint;dest text;expected jsonb;actual jsonb;proof jsonb;
begin
 select owner_id,revision into strict u,r from portfleet_v2.native_workspace where enabled;
 m:=portfleet_v2.backup_manifest(u);h:=m->'head';
 if (h->>'revision')::bigint<>r or jsonb_typeof(m->'counts')<>'object' then raise exception 'BACKUP_MANIFEST_FAILED';end if;
 insert into pg_temp.pf_security_results values('revision-pinned manifest');
 for c in select * from portfleet_v2.backup_catalog() loop
  cnt:=(m->'counts'->>c.section)::bigint;ofs:=0;dest:='pf_restore_'||c.section;
  -- Typed scratch tables preserve all column values but do not represent
  -- an authorized production restore or migration of authentication accounts.
  execute format('create temp table %I (like %I.%I including constraints) on commit drop',dest,c.ns,c.tab);
  loop
   page:=portfleet_v2.backup_page(u,h,c.section,ofs,1);items:=page->'rows';
   if page->'head' is distinct from h or (page->>'offset')::bigint<>ofs or (page->>'next_offset')::bigint<>ofs+jsonb_array_length(items) then raise exception 'BAD_BACKUP_PAGE';end if;
   exit when jsonb_array_length(items)=0;
   execute format('insert into pg_temp.%I select * from jsonb_populate_recordset(null::%I.%I,$1)',dest,c.ns,c.tab) using (select jsonb_agg(x::jsonb) from jsonb_array_elements_text(items) x);
   ofs:=ofs+jsonb_array_length(items);
   if ofs>cnt then raise exception 'BACKUP_COUNT_OVERFLOW';end if;
  end loop;
  if ofs<>cnt then raise exception 'MISSING_BACKUP_ROWS';end if;
  execute format('select coalesce(jsonb_agg(to_jsonb(q) order by q.%I),''[]'') from pg_temp.%I q',c.sortcol,dest) into actual;
  if c.scoped then execute format('select coalesce(jsonb_agg(to_jsonb(q) order by q.%I),''[]'') from %I.%I q where owner_id=$1',c.sortcol,c.ns,c.tab) into expected using u;
  else execute format('select coalesce(jsonb_agg(to_jsonb(q) order by q.%I),''[]'') from %I.%I q',c.sortcol,c.ns,c.tab) into expected;end if;
  if actual is distinct from expected then raise exception 'RESTORE_PARITY_FAILED:%',c.section;end if;
  insert into pg_temp.pf_security_results values('typed restore parity: '||c.section);
 end loop;
 if (select coalesce(sum(case when kind='استلام' then qty else -qty end),0) from pg_temp.pf_restore_fuel)<>80 or (select meter from pg_temp.pf_restore_assets where record_id='cut-car')<>110 then raise exception 'RESTORED_ACCOUNTING_FAILED';end if;
 if exists(select 1 from pg_temp.pf_restore_fuel f where f.asset_id is not null and not exists(select 1 from pg_temp.pf_restore_assets a where a.owner_id=f.owner_id and a.record_id=f.asset_id)) then raise exception 'RESTORED_REFERENCE_FAILED';end if;
 insert into pg_temp.pf_security_results values('restored balance, meter and fuel references');
 begin perform portfleet_v2.backup_page(u,jsonb_set(h,'{revision}',to_jsonb(r-1)),'assets',0,1);raise exception 'STALE_BACKUP_ACCEPTED';exception when serialization_failure then insert into pg_temp.pf_security_results values('stale backup refused');end;
 begin perform portfleet_v2.backup_page(u,h,'auth.users',0,1);raise exception 'INVALID_SECTION_ACCEPTED';exception when invalid_parameter_value then insert into pg_temp.pf_security_results values('invalid section refused');end;
 begin perform portfleet_v2.backup_page(u,h,'assets',0,101);raise exception 'INVALID_LIMIT_ACCEPTED';exception when invalid_parameter_value then insert into pg_temp.pf_security_results values('invalid limit refused');end;
 if portfleet_guard.native_backup_mfa() is distinct from false then raise exception 'MFA_CHECK_FAILED';end if;
 insert into pg_temp.pf_security_results values('no-session MFA denial');
 proof:=portfleet_v2.security_release_preflight(u);
 if proof->>'mfa_ready' is distinct from 'false' then raise exception 'MFA_GATE_UNEXPECTED';end if;
 insert into pg_temp.pf_security_results values('MFA activation blocker detected');
end $test$;
select count(*) passed from pg_temp.pf_security_results;

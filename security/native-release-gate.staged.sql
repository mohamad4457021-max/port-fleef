-- FINAL STAGED RELEASE GATE: run after native-backup.staged.sql and after the rollback tests.
-- Keep RPC grants disabled until real owner enrollment and integrated client verification.
create or replace function public.portfleet_native_submit(p_operation uuid,p_expected bigint,p_action text,p_arguments jsonb)
returns bigint language plpgsql security definer set search_path to '' as $f$
declare u uuid:=auth.uid();
begin
 if not portfleet_guard.native_backup_mfa() then raise exception 'OWNER_REQUIRED' using errcode='42501';end if;
 return portfleet_v2.native_apply(u,u,p_operation,p_expected,p_action,p_arguments);
end $f$;
create or replace function public.portfleet_native_manifest() returns jsonb language plpgsql security definer set search_path to '' as $f$
begin
 if not portfleet_guard.native_backup_mfa() then raise exception 'OWNER_REQUIRED' using errcode='42501';end if;
 return portfleet_v2.native_manifest(auth.uid());
end $f$;
create or replace function public.portfleet_native_page(p_revision bigint,p_section text,p_after bigint,p_limit int) returns jsonb language plpgsql security definer set search_path to '' as $f$
begin
 if not portfleet_guard.native_backup_mfa() then raise exception 'OWNER_REQUIRED' using errcode='42501';end if;
 return portfleet_v2.native_page(auth.uid(),p_revision,p_section,p_after,p_limit);
end $f$;
create or replace function public.portfleet_native_activity(p_revision bigint,p_after bigint,p_limit int) returns jsonb language plpgsql security definer set search_path to '' as $f$
begin
 if not portfleet_guard.native_backup_mfa() then raise exception 'OWNER_REQUIRED' using errcode='42501';end if;
 return portfleet_v2.native_activity(auth.uid(),p_revision,p_after,p_limit);
end $f$;
create or replace function public.portfleet_native_dashboard_report(p_period text) returns jsonb language plpgsql security definer set search_path to '' as $f$
begin
 if not portfleet_guard.native_backup_mfa() then raise exception 'OWNER_REQUIRED' using errcode='42501';end if;
 return portfleet_v2.native_dashboard_report(auth.uid(),p_period);
end $f$;
create or replace function public.portfleet_native_changes(p_since bigint,p_head bigint,p_after bigint,p_limit int) returns jsonb
language plpgsql security definer set search_path to '' as $f$
begin
 if not portfleet_guard.native_backup_mfa() then raise exception 'OWNER_REQUIRED' using errcode='42501';end if;
 return portfleet_v2.native_changes(auth.uid(),p_since,p_head,p_after,p_limit);
end $f$;
create or replace function portfleet_v2.native_activate(p_owner uuid,p_expected bigint,p_digest text)
returns bigint language plpgsql set search_path to '' as $f$
declare r bigint;s jsonb;d text;c jsonb;meta jsonb;
begin
 if (portfleet_v2.security_release_preflight(p_owner)->>'mfa_ready')::boolean is distinct from true then raise exception 'OWNER_MFA_ENROLLMENT_REQUIRED' using errcode='42501';end if;
 -- The operator must independently verify backups and retire old clients before calling.
 select revision,snapshot into r,s from public.portfleet_state where owner_id=p_owner for update;
 if not found or r is distinct from p_expected then raise exception 'REVISION_CONFLICT' using errcode='40001';end if;
 if exists(select 1 from portfleet_v2.native_workspace where owner_id=p_owner) then raise exception 'ALREADY_MIGRATED' using errcode='55000';end if;
 if not exists(select 1 from public.portfleet_owner where user_id=p_owner) then raise exception 'OWNER_REQUIRED' using errcode='42501';end if;
 d:=encode(sha256(convert_to(s::text,'UTF8')),'hex');
 if d is distinct from p_digest then raise exception 'CHECKPOINT_DIGEST_MISMATCH' using errcode='22023';end if;
 perform 1 from portfleet_v2.workspace where owner_id=p_owner and source_revision=r for update;
 if not found then raise exception 'WORKSPACE_NOT_READY' using errcode='55000';end if;
 if not exists(select 1 from portfleet_v2.read_compat_snapshot(p_owner) t where t.revision=r and t.snapshot=s)
 or (select count(*) from portfleet_v2.verify_owner(p_owner) v where v.exact_match and v.source_count=v.staged_count)<>12
 or exists(select 1 from portfleet_v2.preflight_snapshot(s)) then raise exception 'MIGRATION_PARITY_FAILED' using errcode='55000';end if;
 if exists(select 1 from portfleet_v2.api_workspace where owner_id=p_owner)
 or exists(select 1 from portfleet_v2.api_grant where owner_id=p_owner)
 or exists(select 1 from portfleet_v2.server_audit where owner_id=p_owner)
 or exists(select 1 from portfleet_v2.fuel_transaction where owner_id=p_owner)
 or exists(select 1 from portfleet_v2.inventory_transaction where owner_id=p_owner)
 or exists(select 1 from portfleet_v2.maintenance_transition where owner_id=p_owner)
 or exists(select 1 from portfleet_v2.request_decision where owner_id=p_owner)
 or exists(select 1 from portfleet_v2.crane_registration where owner_id=p_owner)
 or exists(select 1 from portfleet_v2.trip_event where owner_id=p_owner)
 or exists(select 1 from portfleet_v2.assignment_new where owner_id=p_owner)
 or exists(select 1 from portfleet_v2.assignment_end where owner_id=p_owner)
 then raise exception 'UNMIGRATED_INDEPENDENT_DATA' using errcode='55000';end if;
 insert into public.portfleet_secure_archive(owner_id,revision,snapshot,changed_by) values(p_owner,r,s,null) on conflict(owner_id,revision) do nothing;
 if not exists(select 1 from public.portfleet_secure_archive a where a.owner_id=p_owner and a.revision=r and a.snapshot=s) then raise exception 'CHECKPOINT_ARCHIVE_MISMATCH' using errcode='55000';end if;
 select jsonb_object_agg(v.section,v.source_count) into c from portfleet_v2.verify_owner(p_owner) v;
 meta:=s-array['assets','staff','parts','plans','work','requests','assignments','cranes','fuel','moves','oils','audit'];
 insert into portfleet_v2.native_workspace(owner_id,revision,checkpoint_revision,enabled,metadata) values(p_owner,r,r,true,meta);
 insert into portfleet_v2.native_checkpoint(owner_id,revision,snapshot_sha256,counts) values(p_owner,r,d,c);
 return r;
end $f$;

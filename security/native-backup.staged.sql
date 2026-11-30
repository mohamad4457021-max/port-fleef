-- STAGED: independent native backup export; no client grants or production activation.
-- Apply after native-record-engine, native-read-reports, native-staff and native-cutover-sync.
-- Includes typed operational data, native history and current staff authorization state.
-- Excludes Auth credentials, personal workspaces, and legacy archives (back up separately).
create function portfleet_v2.backup_catalog()
returns table(section text,ns text,tab text,sortcol text,scoped boolean)
language sql immutable set search_path to '' as $f$
 values
 ('assets','portfleet_v2','assets','source_position',true),
 ('staff','portfleet_v2','staff','source_position',true),
 ('parts','portfleet_v2','parts','source_position',true),
 ('plans','portfleet_v2','plans','source_position',true),
 ('work','portfleet_v2','work','source_position',true),
 ('requests','portfleet_v2','requests','source_position',true),
 ('assignments','portfleet_v2','assignments','source_position',true),
 ('cranes','portfleet_v2','cranes','source_position',true),
 ('fuel','portfleet_v2','fuel','source_position',true),
 ('moves','portfleet_v2','moves','source_position',true),
 ('oils','portfleet_v2','oils','source_position',true),
 ('audit','portfleet_v2','audit','source_position',true),
 ('workspace','portfleet_v2','native_workspace','owner_id',true),
 ('checkpoint','portfleet_v2','native_checkpoint','owner_id',true),
 ('receipts','portfleet_v2','native_receipt','resulting_revision',true),
 ('deleted','portfleet_v2','native_deleted','operation_id',true),
 ('changes','portfleet_v2','native_change','seq',true),
 ('staff_permissions','public','portfleet_staff_access','user_id',false),
 ('staff_history','public','portfleet_staff_history','id',false),
 ('staff_operations','public','portfleet_staff_operations','id',true)
$f$;
-- Same lock ordering as staff request path: permission rows/table first, then native head.
-- Table locks are short-lived for each call, not held while the client downloads.
create function portfleet_v2.backup_head(u uuid)
returns jsonb language plpgsql set search_path to '' as $f$
declare r bigint;permissions_hash text; history_count bigint;history_tail bigint;
begin
 if (select count(*) from public.portfleet_owner)<>1 or not exists(select 1 from public.portfleet_owner where user_id=u) then raise exception 'OWNER_SCOPE_REQUIRED' using errcode='42501';end if;
 lock table public.portfleet_staff_access in share mode;
 lock table public.portfleet_staff_history in share mode;
 r:=portfleet_v2.native_revision(u);
 select encode(sha256(convert_to(coalesce(jsonb_agg(to_jsonb(a) order by a.user_id),'[]'::jsonb)::text,'UTF8')),'hex') into permissions_hash from public.portfleet_staff_access a;
 select count(*),coalesce(max(id),0) into history_count,history_tail from public.portfleet_staff_history;
 return jsonb_build_object('revision',r,'permissions_sha256',permissions_hash,'history_count',history_count,'history_tail',history_tail);
end $f$;
create function portfleet_v2.backup_manifest(u uuid)
returns jsonb language plpgsql set search_path to '' as $f$
declare h jsonb;c record;n bigint;counts jsonb:='{}'::jsonb;
begin
 h:=portfleet_v2.backup_head(u);
 for c in select * from portfleet_v2.backup_catalog() loop
  if c.scoped then execute format('select count(*) from %I.%I where owner_id=$1',c.ns,c.tab) into n using u;
  else execute format('select count(*) from %I.%I',c.ns,c.tab) into n;end if;
  counts:=jsonb_set(counts,array[c.section],to_jsonb(n),true);
 end loop;
 return jsonb_build_object('format','portfleet-native-backup','version',1,'owner',u,'head',h,'counts',counts);
end $f$;
create function portfleet_v2.backup_page(u uuid,p_head jsonb,p_section text,p_offset bigint,p_limit int)
returns jsonb language plpgsql set search_path to '' as $f$
declare c record;h jsonb;data jsonb;
begin
 if p_offset is null or p_offset<0 or p_limit is null or p_limit not between 1 and 100 then raise exception 'INVALID_BACKUP_PAGE' using errcode='22023';end if;
 select * into c from portfleet_v2.backup_catalog() where section=p_section;
 if not found then raise exception 'INVALID_BACKUP_SECTION' using errcode='22023';end if;
 h:=portfleet_v2.backup_head(u);
 if h is distinct from p_head then raise exception 'BACKUP_REVISION_CHANGED' using errcode='40001';end if;
 if c.scoped then
  execute format('select coalesce(jsonb_agg(to_jsonb(q)::text order by q.%I),''[]''::jsonb) from (select * from %I.%I where owner_id=$1 order by %I limit $2 offset $3) q',c.sortcol,c.ns,c.tab,c.sortcol) into data using u,p_limit,p_offset;
 else
  execute format('select coalesce(jsonb_agg(to_jsonb(q)::text order by q.%I),''[]''::jsonb) from (select * from %I.%I order by %I limit $1 offset $2) q',c.sortcol,c.ns,c.tab,c.sortcol) into data using p_limit,p_offset;
 end if;
 return jsonb_build_object('head',h,'section',p_section,'offset',p_offset,'rows',data,'next_offset',p_offset+jsonb_array_length(data));
end $f$;

-- Independently require a verified, active owner TOTP session even if the
-- global owner_active MFA migration has not been activated yet.
create function portfleet_guard.native_backup_mfa()
returns boolean language sql stable security definer set search_path to '' as $f$
 select portfleet_guard.owner_active()
 and coalesce((select auth.jwt())->>'aal'='aal2',false)
 and exists(select 1 from auth.sessions s join public.portfleet_owner o on o.user_id=s.user_id
 where o.user_id=(select auth.uid()) and s.id=portfleet_guard.session_uuid((select auth.jwt())->>'session_id')
 and s.aal='aal2' and (s.not_after is null or s.not_after>now())
 and exists(select 1 from auth.mfa_factors f where f.user_id=o.user_id and f.status='verified' and f.factor_type='totp'))
$f$;
create function public.portfleet_native_backup_manifest()
returns jsonb language plpgsql security definer set search_path to '' as $f$
begin
 if not portfleet_guard.native_backup_mfa() then raise exception 'OWNER_MFA_REQUIRED' using errcode='42501';end if;
 return portfleet_v2.backup_manifest(auth.uid());
end $f$;
create function public.portfleet_native_backup_page(p_head jsonb,p_section text,p_offset bigint,p_limit int)
returns jsonb language plpgsql security definer set search_path to '' as $f$
begin
 if not portfleet_guard.native_backup_mfa() then raise exception 'OWNER_MFA_REQUIRED' using errcode='42501';end if;
 return portfleet_v2.backup_page(auth.uid(),p_head,p_section,p_offset,p_limit);
end $f$;
revoke all on function portfleet_guard.native_backup_mfa(),portfleet_v2.backup_catalog(),portfleet_v2.backup_head(uuid),portfleet_v2.backup_manifest(uuid),portfleet_v2.backup_page(uuid,jsonb,text,bigint,int),public.portfleet_native_backup_manifest(),public.portfleet_native_backup_page(jsonb,text,bigint,int) from public,anon,authenticated;
-- Release gate, not an assertion that a backup exists. Activation remains
-- private and requires the owner's enrollment plus independently verified backup.
create function portfleet_v2.security_release_preflight(p_owner uuid)
returns jsonb language plpgsql set search_path to '' as $f$
declare mfa boolean; session_ok boolean;
begin
 select exists(select 1 from auth.mfa_factors f where f.user_id=p_owner and f.status='verified' and f.factor_type='totp') into mfa;
 select exists(select 1 from auth.sessions s join auth.users u on u.id=s.user_id where s.user_id=p_owner and s.aal='aal2' and (s.not_after is null or s.not_after>now()) and u.email_confirmed_at is not null and u.deleted_at is null and not u.is_anonymous and (u.banned_until is null or u.banned_until<=now())) into session_ok;
 return jsonb_build_object('owner',exists(select 1 from public.portfleet_owner where user_id=p_owner),'verified_totp',mfa,'active_aal2',session_ok,'mfa_ready',mfa and session_ok);
end $f$;
revoke all on function portfleet_v2.security_release_preflight(uuid) from public,anon,authenticated;

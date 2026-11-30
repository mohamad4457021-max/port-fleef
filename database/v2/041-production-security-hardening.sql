-- Production security review / phase 1.
begin;
set local lock_timeout='5s';
-- The unused experimental API must remain inaccessible until a separately
-- reviewed release. Current owner and staff clients use only public RPCs.
do $$ begin
 if exists(select 1 from portfleet_v2.api_workspace) then raise exception 'ACTIVE_EXPERIMENTAL_WORKSPACE';end if;
end $$;
revoke all on schema portfleet_v2_api from public,anon,authenticated;
revoke all on all functions in schema portfleet_v2_api from public,anon,authenticated;
-- Deprecated administrative routes are absent from both current PWA clients.
revoke all on function public.portfleet_staff_list() from public,anon,authenticated;
revoke all on function public.portfleet_staff_set(uuid,boolean,text[]) from public,anon,authenticated;
revoke all on function public.portfleet_staff_update(uuid,bigint,boolean,text[],text,text,text,text) from public,anon,authenticated;
revoke all on function public.portfleet_staff_update_v810(uuid,bigint,boolean,text[],text,text,text,text,text[]) from public,anon,authenticated;

-- Current account state, rather than mutable client metadata.
-- No caller-supplied user identifier; used by the three existing SELECT policies.
create function portfleet_guard.account_active()
returns boolean language sql stable security definer set search_path='' as $$
 select exists(select 1 from auth.users u where u.id=(select auth.uid()) and u.email_confirmed_at is not null
 and not u.is_anonymous and u.deleted_at is null and (u.banned_until is null or u.banned_until<=now()))
$$;
revoke all on function portfleet_guard.account_active() from public,anon,authenticated;
grant execute on function portfleet_guard.account_active() to authenticated;
create function portfleet_guard.owner_active()
returns boolean language sql stable security invoker set search_path='' as $$
 select portfleet_guard.account_active() and exists(select 1 from public.portfleet_owner o where o.user_id=auth.uid())
$$;
revoke all on function portfleet_guard.owner_active() from public,anon,authenticated;
do $$ begin
 if not exists(select 1 from public.portfleet_owner o join auth.users u on u.id=o.user_id where u.email_confirmed_at is not null and not u.is_anonymous and u.deleted_at is null and (u.banned_until is null or u.banned_until<=now())) then raise exception 'NO_ELIGIBLE_OWNER';end if;
end $$;
alter policy owner_access on public.portfleet_owner using ((select auth.uid())=user_id and (select portfleet_guard.account_active()));
alter policy portfleet_personal_state_self_read on public.portfleet_personal_state using (user_id=(select auth.uid()) and (select portfleet_guard.account_active()));
alter policy portfleet_state_owner_read on public.portfleet_state using (owner_id=(select auth.uid()) and (select portfleet_guard.account_active()) and exists(select 1 from public.portfleet_owner o where o.user_id=(select auth.uid())));
create or replace function portfleet_v2.staff_permission()
returns setof public.portfleet_staff_access language sql security invoker set search_path='' as $$
 select a.* from public.portfleet_staff_access a join auth.users u on u.id=a.user_id
 where a.user_id=auth.uid() and a.enabled and u.email_confirmed_at is not null and not u.is_anonymous
 and u.deleted_at is null and (u.banned_until is null or u.banned_until<=now())
 for share of a
$$;
revoke all on function portfleet_v2.staff_permission() from public,anon,authenticated;
CREATE OR REPLACE FUNCTION public.portfleet_archive_list()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if not portfleet_guard.owner_active() then
  raise exception 'OWNER_REQUIRED' using errcode='42501';
 end if;
 return coalesce((select jsonb_agg(to_jsonb(q) order by q.revision desc) from (
 select a.revision,a.archived_at,
 (select u.email from auth.users u where u.id=a.changed_by) as actor_email,
 octet_length(a.snapshot::text) as bytes
 from public.portfleet_secure_archive a where a.owner_id=auth.uid()
 order by a.revision desc limit 5
 ) q),'[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION public.portfleet_archive_read(p_revision bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare result jsonb;
begin
 if not portfleet_guard.owner_active() then
  raise exception 'OWNER_REQUIRED' using errcode='42501';
 end if;
 if p_revision is null or p_revision<1 then raise exception 'INVALID_REVISION' using errcode='22023'; end if;
 select a.snapshot into result from public.portfleet_secure_archive a where a.owner_id=auth.uid() and a.revision=p_revision;
 if not found then raise exception 'ARCHIVE_NOT_FOUND' using errcode='22023'; end if;
 return result;
end;
$function$;

CREATE OR REPLACE FUNCTION public.portfleet_dashboard_report(p_period text DEFAULT 'month'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare u uuid:=auth.uid();
begin
 if not portfleet_guard.owner_active() then
 raise exception 'OWNER_REQUIRED' using errcode='42501';end if;
 return portfleet_v2.dashboard_report(u,p_period);
end $function$;

CREATE OR REPLACE FUNCTION public.portfleet_personal_save(p_expected bigint, p_snapshot jsonb)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_user uuid := auth.uid();
  v_revision bigint;
  v_key text;
begin
  if not portfleet_guard.account_active() then raise exception 'CONFIRMED_ACCOUNT_REQUIRED' using errcode = '42501'; end if;
  if p_expected is null or p_expected < 0
     or jsonb_typeof(p_snapshot) is distinct from 'object'
     or p_snapshot->'version' is distinct from '1'::jsonb
     or octet_length(p_snapshot::text) > 2097152
  then raise exception 'INVALID_SNAPSHOT' using errcode = '22023'; end if;
  foreach v_key in array array['assets','staff','requests','assignments','cranes','fuel','work','plans','parts','moves','oils','audit'] loop
    if jsonb_typeof(p_snapshot->v_key) is distinct from 'array' then
      raise exception 'INVALID_SNAPSHOT' using errcode = '22023';
    end if;
    if exists(select 1 from jsonb_array_elements(p_snapshot->v_key) as x(value)
      where jsonb_typeof(x.value) is distinct from 'object'
         or jsonb_typeof(x.value->'id') is distinct from 'string') then
      raise exception 'INVALID_RECORD' using errcode = '22023';
    end if;
  end loop;
  if p_expected = 0 then
    insert into public.portfleet_personal_state(user_id,revision,snapshot)
    values(v_user,1,p_snapshot) on conflict(user_id) do nothing
    returning revision into v_revision;
  else
    update public.portfleet_personal_state set revision=revision+1,snapshot=p_snapshot,updated_at=now()
    where user_id=v_user and revision=p_expected returning revision into v_revision;
  end if;
  if v_revision is null then raise exception 'REVISION_CONFLICT' using errcode='40001'; end if;
  return v_revision;
end;
$function$;

CREATE OR REPLACE FUNCTION public.portfleet_read_v2()
 RETURNS TABLE(revision bigint, snapshot jsonb)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare u uuid:=auth.uid();
begin
 if not portfleet_guard.owner_active() then
  raise exception 'OWNER_REQUIRED' using errcode='42501';
 end if;
 -- Empty initial workspace is distinct from projection failure.
 if not exists(select 1 from public.portfleet_state s where s.owner_id=u) then return;end if;
 return query select r.revision,r.snapshot from portfleet_v2.read_compat_snapshot(u) r;
end $function$;

CREATE OR REPLACE FUNCTION public.portfleet_save(p_expected bigint, p_snapshot jsonb)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_owner uuid:=auth.uid(); v_revision bigint; v_current jsonb; v_result bigint; primary_mode text;
begin
 if not portfleet_guard.owner_active() then
  raise exception 'OWNER_REQUIRED' using errcode='42501';
 end if;
 if p_expected is null or p_expected<0 then
  raise exception 'INVALID_SNAPSHOT' using errcode='22023';
 end if;
 perform portfleet_guard.validate_snapshot(p_snapshot);
 select revision,snapshot into v_revision,v_current from public.portfleet_state where owner_id=v_owner for update;
 if not found then
  if p_expected<>0 then raise exception 'REVISION_CONFLICT' using errcode='40001';end if;
  insert into public.portfleet_state(owner_id,revision,snapshot) values(v_owner,1,p_snapshot)
  on conflict(owner_id) do nothing returning revision into v_result;
  if v_result is not null then return v_result;end if;
  -- Another writer initialized the row first: inspect its committed revision.
  select revision,snapshot into v_revision,v_current from public.portfleet_state where owner_id=v_owner for update;
 end if;
 primary_mode:=portfleet_v2.write_authority(v_owner);
 if primary_mode='v2' then
  -- Lock order is legacy state then workspace. The snapshot returned from V2
  -- is the baseline; the V1 copy must match before we change anything.
  select r.revision,r.snapshot into strict v_revision,v_current from portfleet_v2.read_compat_snapshot(v_owner) r;
 end if;
 if v_revision-1=p_expected and v_current=p_snapshot then
  if not exists(select 1 from portfleet_v2.projection_status p where p.owner_id=v_owner and p.state='ready' and p.source_revision=v_revision and p.projected_revision=v_revision) then
   raise exception 'PROJECTION_NOT_READY' using errcode='40001';
  end if;
  return v_revision;
 end if;
 if v_revision is distinct from p_expected then raise exception 'REVISION_CONFLICT' using errcode='40001';end if;
 if primary_mode='v2' then
  perform portfleet_v2.prepare_primary_write(v_owner,v_revision,v_current,p_snapshot);
 end if;
 update public.portfleet_state set revision=revision+1,snapshot=p_snapshot,updated_at=now()
 where owner_id=v_owner and revision=p_expected returning revision into v_result;
 if v_result is null then raise exception 'REVISION_CONFLICT' using errcode='40001';end if;
 return v_result;
end $function$;

CREATE OR REPLACE FUNCTION public.portfleet_staff_directory(p_search text DEFAULT ''::text, p_filter text DEFAULT 'all'::text, p_offset integer DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 result jsonb;
begin
 if not portfleet_guard.owner_active() then
  raise exception 'OWNER_REQUIRED' using errcode='42501';
 end if;
 if p_search is null or char_length(p_search)>200 or p_offset is null or p_offset<0 or p_filter is null or p_filter not in ('all','shared','personal','unconfirmed','staff') then
  raise exception 'INVALID_FILTER' using errcode='22023';
 end if;
 with accounts as (
 select u.id,u.email,u.created_at,(u.email_confirmed_at is not null) as confirmed,
 coalesce(a.enabled,false) as enabled,coalesce(a.sections,'{}'::text[]) as sections,
 coalesce(a.detail_sections,'{}'::text[]) as detail_sections,
 coalesce(a.request_create,false) as request_create,
 coalesce(a.full_name,'') as full_name,coalesce(a.department,'') as department,
 coalesce(a.job_title,'') as job_title,coalesce(a.employee_no,'') as employee_no,
 coalesce(a.revision,0) as revision,a.updated_at
 from auth.users u left join public.portfleet_staff_access a on a.user_id=u.id
 where u.email is not null and not exists(select 1 from public.portfleet_owner o where o.user_id=u.id)
 ), filtered as (
 select * from accounts where
 (p_filter='all' or (p_filter='shared' and enabled) or (p_filter='personal' and not enabled) or (p_filter='unconfirmed' and not confirmed) or (p_filter='staff' and (full_name<>'' or employee_no<>'')))
 and (p_search='' or strpos(lower(concat_ws(' ',email,full_name,department,job_title,employee_no)),lower(p_search))>0)
 ), page_rows as (select * from filtered order by created_at desc,id limit 50 offset p_offset)
 select jsonb_build_object(
 'total',(select count(*) from filtered),
 'counts',(select jsonb_build_object('all',count(*),'shared',count(*) filter(where enabled),'personal',count(*) filter(where not enabled),'unconfirmed',count(*) filter(where not confirmed)) from accounts),
 'rows',coalesce((select jsonb_agg(to_jsonb(p) order by p.created_at desc,p.id) from page_rows p),'[]'::jsonb)
 ) into result;
 return result;
end;
$function$;

CREATE OR REPLACE FUNCTION public.portfleet_staff_history_list()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if not portfleet_guard.owner_active() then
  raise exception 'OWNER_REQUIRED' using errcode='42501';
 end if;
 return coalesce((select jsonb_agg(to_jsonb(q) order by q.id desc) from (
 select h.id,h.target_email,h.changed_at,h.previous,h.current_value,
 (select u.email from auth.users u where u.id=h.actor_id) as actor_email
 from public.portfleet_staff_history h order by h.id desc limit 100
 ) q),'[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION public.portfleet_staff_operation_list()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if not portfleet_guard.owner_active() then
  raise exception 'OWNER_REQUIRED' using errcode='42501';
 end if;
 return coalesce((select jsonb_agg(to_jsonb(q) order by q.created_at desc,q.id desc) from (
 select id,actor_email,actor_name,created_at,operation,payload,resulting_revision
 from public.portfleet_staff_operations where owner_id=auth.uid()
 order by created_at desc,id desc limit 100
 ) q),'[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION public.portfleet_staff_track()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 before_value jsonb;
 after_value jsonb;
begin
 if not portfleet_guard.owner_active() then
  raise exception 'OWNER_REQUIRED' using errcode='42501';
 end if;
 if new.enabled and not exists(select 1 from auth.users where id=new.user_id and email_confirmed_at is not null and not is_anonymous and deleted_at is null and (banned_until is null or banned_until<=now())) then
  raise exception 'EMAIL_CONFIRMATION_REQUIRED' using errcode='22023';
 end if;
 new.detail_sections:=array(select distinct v from unnest(new.detail_sections) as x(v) where v=any(new.sections) and new.enabled order by v);
 new.request_create:=new.request_create and new.enabled and 'requests'=any(new.sections) and 'requests'=any(new.detail_sections);
 if tg_op='UPDATE' then
  if old.user_id<>new.user_id then raise exception 'INVALID_ACCOUNT' using errcode='22023'; end if;
  before_value:=jsonb_build_object('name',old.full_name,'department',old.department,'job',old.job_title,'employee_no',old.employee_no,'enabled',old.enabled,'sections',old.sections,'details',old.detail_sections,'request_create',old.request_create);
  new.revision:=old.revision+1;
 else
  new.revision:=1;
 end if;
 new.updated_at:=now();
 after_value:=jsonb_build_object('name',new.full_name,'department',new.department,'job',new.job_title,'employee_no',new.employee_no,'enabled',new.enabled,'sections',new.sections,'details',new.detail_sections,'request_create',new.request_create);
 if before_value is distinct from after_value then
  insert into public.portfleet_staff_history(actor_id,target_id,target_email,previous,current_value)
  values(auth.uid(),new.user_id,(select email from auth.users where id=new.user_id),before_value,after_value);
 end if;
 return new;
end;
$function$;

CREATE OR REPLACE FUNCTION public.portfleet_staff_update_v811(p_user uuid, p_expected bigint, p_enabled boolean, p_sections text[], p_name text, p_department text, p_job text, p_number text, p_details text[], p_request_create boolean)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 result bigint;
begin
 if not portfleet_guard.owner_active() then
  raise exception 'OWNER_REQUIRED' using errcode='42501';
 end if;
 if p_user is null or p_expected is null or p_expected<0 or p_enabled is null
 or p_sections is null or cardinality(p_sections)>6 or array_position(p_sections,null) is not null
 or not (p_sections <@ array['cranes','requests','assignments','parts','fuel','oils']::text[])
 or (p_enabled and cardinality(p_sections)=0)
 or p_details is null or cardinality(p_details)>6 or array_position(p_details,null) is not null
 or not (p_details <@ p_sections) or (not p_enabled and cardinality(p_details)>0)
 or p_request_create is null or (p_request_create and (not p_enabled or not ('requests'=any(p_sections)) or not ('requests'=any(p_details))))
 or not exists(select 1 from auth.users where id=p_user and email is not null)
 or exists(select 1 from public.portfleet_owner where user_id=p_user)
 or p_name is null or char_length(p_name)>120
 or p_department is null or char_length(p_department)>120
 or p_job is null or char_length(p_job)>120
 or p_number is null or char_length(p_number)>60 then
  raise exception 'INVALID_ACCESS' using errcode='22023';
 end if;
 if p_expected=0 then
  -- Lock on the account row so a stale insert cannot create a false history entry.
  perform 1 from auth.users where id=p_user for update;
  if exists(select 1 from public.portfleet_staff_access where user_id=p_user) then
   raise exception 'REVISION_CONFLICT' using errcode='40001';
  end if;
  insert into public.portfleet_staff_access(user_id,enabled,sections,full_name,department,job_title,employee_no,detail_sections,request_create)
  values(p_user,p_enabled,p_sections,btrim(p_name),btrim(p_department),btrim(p_job),btrim(p_number),p_details,p_request_create)
  returning revision into result;
 else
  update public.portfleet_staff_access set enabled=p_enabled,sections=p_sections,full_name=btrim(p_name),
  department=btrim(p_department),job_title=btrim(p_job),employee_no=btrim(p_number),detail_sections=p_details,request_create=p_request_create
  where user_id=p_user and revision=p_expected returning revision into result;
 end if;
 if result is null then raise exception 'REVISION_CONFLICT' using errcode='40001'; end if;
 return result;
end;
$function$;

-- Preserve append-only server histories (distinct from editable display audit).
create trigger staff_history_append_only before update or delete or truncate on public.portfleet_staff_history for each statement execute function portfleet_v2.reject_audit_mutation();
create trigger staff_operations_append_only before update or delete or truncate on public.portfleet_staff_operations for each statement execute function portfleet_v2.reject_audit_mutation();
notify pgrst,'reload schema';
commit;

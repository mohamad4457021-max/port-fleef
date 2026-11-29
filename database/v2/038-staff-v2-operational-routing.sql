-- Employee V2 compatibility migration. No permission duplication: the
-- existing account permission table remains the single authoritative ACL.
-- All shared operational reads use relational V2; the only currently granted
-- shared write is create_service_request and uses the same authority router.
-- Personal workspaces are intentionally isolated and unchanged.
begin;
set local lock_timeout='5s';
lock table public.portfleet_state in share row exclusive mode;
create function portfleet_v2.staff_permission()
returns setof public.portfleet_staff_access language sql security invoker set search_path='' as $$
 select a.* from public.portfleet_staff_access a join auth.users u on u.id=a.user_id
 where a.user_id=auth.uid() and a.enabled and u.email_confirmed_at is not null
 for share of a
$$;
revoke all on function portfleet_v2.staff_permission() from public,anon,authenticated;

CREATE OR REPLACE FUNCTION public.portfleet_staff_add_request(p_id uuid, p_department text, p_purpose text, p_start text, p_end text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_actor uuid := auth.uid();
 v_email text;
 v_name text;
 v_owner uuid;
 v_state jsonb;
 v_revision bigint;
 v_request jsonb;
 v_previous jsonb;
 v_existing public.portfleet_staff_operations%rowtype;
 v_start timestamp;
 v_end timestamp;
begin
 -- Lock the permission row until the write commits, so permission revocation is serialized.
 select u.email,a.full_name into v_email,v_name
 from portfleet_v2.staff_permission() a join auth.users u on u.id=a.user_id
 where a.request_create and 'requests'=any(a.sections) and 'requests'=any(a.detail_sections);
 if not found then raise exception 'STAFF_ACCESS_DENIED' using errcode='42501'; end if;
 if p_id is null or p_department is null or char_length(btrim(p_department)) not between 1 and 120
 or p_purpose is null or char_length(btrim(p_purpose)) not between 1 and 500
 or p_start is null or p_end is null
 or p_start !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}$'
 or p_end !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}$'
 then raise exception 'INVALID_REQUEST' using errcode='22023'; end if;
 begin v_start:=p_start::timestamp;v_end:=p_end::timestamp;
 exception when others then raise exception 'INVALID_DATE' using errcode='22023'; end;
 if v_end<=v_start or to_char(v_start,'YYYY-MM-DD"T"HH24:MI')<>p_start
 or to_char(v_end,'YYYY-MM-DD"T"HH24:MI')<>p_end then
 raise exception 'INVALID_DATE' using errcode='22023'; end if;
 v_request:=jsonb_build_object('id',p_id::text,'dept',btrim(p_department),'purpose',btrim(p_purpose),
 'start',p_start,'end',p_end,'status','معلق','created_by',v_actor::text);
 select s.owner_id,s.snapshot,s.revision into v_owner,v_state,v_revision
 from public.portfleet_state s join public.portfleet_owner o on o.user_id=s.owner_id for update of s;
 if not found then raise exception 'OWNER_SNAPSHOT_REQUIRED' using errcode='22023'; end if;
 select r.revision,r.snapshot into strict v_revision,v_state from portfleet_v2.read_compat_snapshot(v_owner) r;
 v_previous:=v_state;
 -- Same id and payload may safely be retried after a lost response.
 select * into v_existing from public.portfleet_staff_operations where id=p_id;
 if found then
  if v_existing.actor_id=v_actor and v_existing.owner_id=v_owner and v_existing.payload=v_request then
   return jsonb_build_object('id',p_id,'revision',v_existing.resulting_revision);
  end if;
  raise exception 'DUPLICATE_REQUEST_ID' using errcode='22023';
 end if;
 if exists(select 1 from jsonb_array_elements(v_state->'requests') as x(value) where x.value->>'id'=p_id::text) then
  raise exception 'DUPLICATE_REQUEST_ID' using errcode='22023';
 end if;
 v_state:=jsonb_set(v_state,'{requests}',(v_state->'requests')||jsonb_build_array(v_request));
 if octet_length(v_state::text)>2097152 then raise exception 'SNAPSHOT_LIMIT' using errcode='22023'; end if;
 if portfleet_v2.write_authority(v_owner)='v2' then
  perform portfleet_v2.prepare_primary_write(v_owner,v_revision,v_previous,v_state);
 end if;
 update public.portfleet_state set snapshot=v_state,revision=revision+1,updated_at=now()
 where owner_id=v_owner returning revision into v_revision;
 insert into public.portfleet_staff_operations(id,actor_id,actor_email,actor_name,owner_id,operation,payload,resulting_revision)
 values(p_id,v_actor,coalesce(v_email,''),coalesce(v_name,''),v_owner,'create_service_request',v_request,v_revision);
 return jsonb_build_object('id',p_id,'revision',v_revision);
end;
$function$;

CREATE OR REPLACE FUNCTION public.portfleet_staff_records(p_section text, p_offset integer DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_owner uuid;
 v_count bigint;
 records jsonb;
 result jsonb;
begin
 if p_section is null or p_section not in ('cranes','requests','assignments','parts','fuel','oils')
 or p_offset is null or p_offset<0 then raise exception 'INVALID_FILTER' using errcode='22023'; end if;
 if not exists(
  select 1 from portfleet_v2.staff_permission() a
  where p_section=any(a.sections) and p_section=any(a.detail_sections)
 ) then raise exception 'STAFF_ACCESS_DENIED' using errcode='42501'; end if;
 select s.owner_id into v_owner from public.portfleet_state s join public.portfleet_owner o on o.user_id=s.owner_id;
 if v_owner is null then return jsonb_build_object('total',0,'rows','[]'::jsonb);end if;
 perform portfleet_v2.require_current_projection(v_owner);
 -- Fixed allowlist above; no user-controlled SQL identifier outside it.
 execute format('select count(*) from portfleet_v2.%I where owner_id=$1',p_section) into v_count using v_owner;
 execute format('select coalesce(jsonb_agg(jsonb_build_object(''r'',q.payload,''ord'',q.source_position) order by q.source_position desc),''[]''::jsonb) from (select payload,source_position from portfleet_v2.%I where owner_id=$1 order by source_position desc limit 50 offset $2) q',p_section)
 into records using v_owner,p_offset;
 with page_rows as (
 select x.value->'r' as r,(x.value->>'ord')::bigint as ord from jsonb_array_elements(records) x(value)
 ), mapped as (
 select ord, case p_section
  when 'cranes' then jsonb_build_object('date',r->>'date','asset',asset_code,'shift',r->>'shift','work',r->>'work','tons',r->>'tons')
  when 'requests' then jsonb_build_object('department',r->>'dept','start',r->>'start','end',r->>'end','status',r->>'status','asset',asset_code)
  when 'assignments' then jsonb_build_object('asset',asset_code,'date',r->>'date','returned',r->>'returned')
  when 'parts' then jsonb_build_object('code',r->>'code','name',r->>'name','qty',r->>'qty','min',r->>'min','compat',r->>'compat')
  when 'fuel' then jsonb_build_object('date',r->>'date','asset',asset_code,'kind',r->>'kind','qty',r->>'qty','meter',r->>'meter')
  when 'oils' then jsonb_build_object('date',r->>'date','asset',asset_code,'oil',r->>'oil','qty',r->>'qty','meter',r->>'meter','nextDate',r->>'nextDate')
 end as row_value
 from page_rows
 cross join lateral (select (select a.code from portfleet_v2.assets a where a.owner_id=v_owner and a.record_id=r->>'asset') as asset_code) b
 )
 select jsonb_build_object('total',v_count,'rows',coalesce(jsonb_agg(row_value order by ord desc),'[]'::jsonb)) into result from mapped;
 return result;
end;
$function$;

CREATE OR REPLACE FUNCTION public.portfleet_staff_overview()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
                                       declare
                                        allowed text[];
                                         v_owner uuid;
                                          result jsonb := '{}'::jsonb;
                                           sect text;
                                            asset_type text;
                                             asset_count bigint;
                                              record_count bigint;
                                              begin
                                               select a.sections into allowed from portfleet_v2.staff_permission() a;
                                                  if allowed is null or cardinality(allowed)=0 then
                                                    raise exception 'STAFF_ACCESS_DENIED' using errcode='42501';
                                                     end if;
                                                      select s.owner_id into v_owner from public.portfleet_state s join public.portfleet_owner o on o.user_id=s.owner_id;
                                                        if v_owner is not null then perform portfleet_v2.require_current_projection(v_owner);end if;
                                                         foreach sect in array allowed loop
                                                           asset_type:=case sect when 'cranes' then 'رافعة' when 'requests' then 'سيارة خدمة' when 'assignments' then 'سيارة مخصصة' else null end;
                                                             if sect not in ('cranes','requests','assignments','parts','fuel','oils') then raise exception 'INVALID_SECTION' using errcode='22023';end if;
                                                               execute format('select count(*) from portfleet_v2.%I where owner_id=$1',sect) into record_count using v_owner;
                                                               if asset_type is not null then
                                                                  select count(*) into asset_count from portfleet_v2.assets x where x.owner_id=v_owner and x.kind=asset_type;
                                                                     result:=result||jsonb_build_object(sect,jsonb_build_object('records',record_count,'assets',asset_count));
                                                                       else
                                                                          result:=result||jsonb_build_object(sect,jsonb_build_object('records',record_count));
                                                                            end if;
                                                                             end loop;
                                                                              return result;
                                                                              end;
                                                                              $function$;

CREATE OR REPLACE FUNCTION public.portfleet_staff_detail_access()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare result jsonb;
begin
 select to_jsonb(a.detail_sections) into result from portfleet_v2.staff_permission() a;
 return coalesce(result,'[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION public.portfleet_staff_can_create_request()
 RETURNS boolean
 LANGUAGE sql
 VOLATILE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select exists(select 1 from portfleet_v2.staff_permission() a
 where a.request_create
 and 'requests'=any(a.sections) and 'requests'=any(a.detail_sections));
$function$;

CREATE OR REPLACE FUNCTION portfleet_v2.set_write_authority(p_owner uuid, p_expected bigint, p_target text)
 RETURNS text
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare r bigint; s jsonb; prior text;
begin
 if p_target is null or p_target not in ('v1','v2') then raise exception 'INVALID_AUTHORITY' using errcode='22023';end if;
 select revision,snapshot into r,s from public.portfleet_state where owner_id=p_owner for update;
 if r is null or p_expected is distinct from r then raise exception 'REVISION_CONFLICT' using errcode='40001';end if;
 prior:=portfleet_v2.write_authority(p_owner);
 if not exists(select 1 from portfleet_v2.read_compat_snapshot(p_owner) x where x.revision=r and x.snapshot=s) then raise exception 'AUTHORITY_RECONCILIATION_FAILED' using errcode='40001';end if;
 if prior=p_target then return prior;end if;
 if p_target='v2' and exists(select 1 from portfleet_v2.api_workspace where owner_id=p_owner) then
  raise exception 'INDEPENDENT_WRITERS_NOT_MIGRATED' using errcode='55000';
 end if;
 insert into public.portfleet_secure_archive(owner_id,revision,snapshot,changed_by) values(p_owner,r,s,auth.uid()) on conflict(owner_id,revision) do nothing;
 if not exists(select 1 from public.portfleet_secure_archive a where a.owner_id=p_owner and a.revision=r and a.snapshot=s) then raise exception 'AUTHORITY_CHECKPOINT_FAILED';end if;
 insert into portfleet_v2.authority_control(owner_id,mode) values(p_owner,p_target)
 on conflict(owner_id) do update set mode=excluded.mode,switched_at=clock_timestamp();
 insert into portfleet_v2.authority_history(owner_id,previous_mode,new_mode,revision,snapshot_digest) values(p_owner,prior,p_target,r,md5(s::text));
 return p_target;
end $function$;

revoke all on function public.portfleet_staff_add_request(uuid,text,text,text,text) from public,anon,authenticated;
grant execute on function public.portfleet_staff_add_request(uuid,text,text,text,text) to authenticated;
revoke all on function public.portfleet_staff_records(text,integer) from public,anon,authenticated;
grant execute on function public.portfleet_staff_records(text,integer) to authenticated;
revoke all on function public.portfleet_staff_overview() from public,anon,authenticated;
grant execute on function public.portfleet_staff_overview() to authenticated;
revoke all on function public.portfleet_staff_can_create_request() from public,anon,authenticated;
grant execute on function public.portfleet_staff_can_create_request() to authenticated;
revoke all on function public.portfleet_staff_detail_access() from public,anon,authenticated;
grant execute on function public.portfleet_staff_detail_access() to authenticated;
revoke all on function portfleet_v2.set_write_authority(uuid,bigint,text) from public,anon,authenticated;
notify pgrst,'reload schema';
commit;

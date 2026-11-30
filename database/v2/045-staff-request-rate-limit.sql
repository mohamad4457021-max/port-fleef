-- Bound successful employee request creation; does not count failed calls,
-- duplicate exact retries, or unrelated employee reads.
begin;
set local lock_timeout='5s';
create index staff_request_recent_idx on public.portfleet_staff_operations(owner_id,actor_id,created_at desc)
where operation='create_service_request';
create function portfleet_guard.staff_request_limit_reached(p_owner uuid,p_actor uuid,p_now timestamptz)
returns boolean language sql stable security invoker set search_path='' as $$
 select exists(
 select 1 from public.portfleet_staff_operations h
 where h.owner_id=p_owner and h.actor_id=p_actor and h.operation='create_service_request'
 and h.created_at>p_now-interval '60 seconds' and h.created_at<=p_now
 order by h.created_at desc offset 19 limit 1
 )
$$;
revoke all on function portfleet_guard.staff_request_limit_reached(uuid,uuid,timestamptz) from public,anon,authenticated;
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
 v_posted_at timestamptz;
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
 -- The central row is locked. Count newly committed requests after exact
 -- retries have already returned; concurrent submissions cannot bypass the cap.
 v_posted_at:=clock_timestamp();
 if portfleet_guard.staff_request_limit_reached(v_owner,v_actor,v_posted_at) then
  raise sqlstate 'PT429' using message='STAFF_REQUEST_RATE_LIMIT';
 end if;
 v_state:=jsonb_set(v_state,'{requests}',(v_state->'requests')||jsonb_build_array(v_request));
 if octet_length(v_state::text)>2097152 then raise exception 'SNAPSHOT_LIMIT' using errcode='22023'; end if;
 if portfleet_v2.write_authority(v_owner)='v2' then
  perform portfleet_v2.prepare_primary_write(v_owner,v_revision,v_previous,v_state);
 end if;
 update public.portfleet_state set snapshot=v_state,revision=revision+1,updated_at=now()
 where owner_id=v_owner returning revision into v_revision;
 insert into public.portfleet_staff_operations(id,actor_id,actor_email,actor_name,owner_id,operation,payload,resulting_revision,created_at)
 values(p_id,v_actor,coalesce(v_email,''),coalesce(v_name,''),v_owner,'create_service_request',v_request,v_revision,v_posted_at);
 return jsonb_build_object('id',p_id,'revision',v_revision);
end;
$function$;

notify pgrst,'reload schema';
commit;

-- Phase 1 of cutover: owner reads from V2; V1 remains central write authority.
-- Preserve the full compatibility shape and any non-section legacy metadata.
-- Never return stale or divergent projections as a successful read.
begin;
create function portfleet_v2.read_compat_snapshot(p_owner uuid)
returns table(revision bigint,snapshot jsonb)
language plpgsql security invoker set search_path='' as $$
declare v_rev bigint; v_source jsonb; v_result jsonb; k text; rows jsonb;
begin
 v_rev:=portfleet_v2.require_current_projection(p_owner);
 select s.snapshot into strict v_source from public.portfleet_state s where s.owner_id=p_owner and s.revision=v_rev;
 v_result:=v_source-array['assets','staff','parts','plans','work','requests','assignments','cranes','fuel','moves','oils','audit'];
 foreach k in array array['assets','staff','parts','plans','work','requests','assignments','cranes','fuel','moves','oils','audit'] loop
  execute format('select coalesce(jsonb_agg(payload order by source_position),''[]''::jsonb) from portfleet_v2.%I where owner_id=$1',k)
   into rows using p_owner;
  v_result:=jsonb_set(v_result,array[k],rows,true);
 end loop;
 if v_result is distinct from v_source then
  raise exception 'V2_READ_RECONCILIATION_FAILED' using errcode='40001';
 end if;
 return query select v_rev,v_result;
end $$;
revoke all on function portfleet_v2.read_compat_snapshot(uuid) from public,anon,authenticated;
create function public.portfleet_read_v2()
returns table(revision bigint,snapshot jsonb)
language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid();
begin
 if u is null or not exists(select 1 from public.portfleet_owner o join auth.users a on a.id=o.user_id where o.user_id=u and a.email_confirmed_at is not null) then
  raise exception 'OWNER_REQUIRED' using errcode='42501';
 end if;
 -- Empty initial workspace is distinct from projection failure.
 if not exists(select 1 from public.portfleet_state s where s.owner_id=u) then return;end if;
 return query select r.revision,r.snapshot from portfleet_v2.read_compat_snapshot(u) r;
end $$;
revoke all on function public.portfleet_read_v2() from public,anon,authenticated;
grant execute on function public.portfleet_read_v2() to authenticated;
notify pgrst,'reload schema';
commit;

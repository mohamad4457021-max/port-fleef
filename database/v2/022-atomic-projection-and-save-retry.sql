-- Compatibility phase: V1 is still the sole authoritative central write path.
-- Atomic projection: a save cannot commit unless V2 reconciles.
-- Preserve the public RPC contract. Exact retry of the immediately preceding
-- revision returns the existing receipt rather than writing a second revision.
-- Requires deployed snapshot guard and 021; no independent V2 engines enabled.
begin;
set local lock_timeout='5s';
lock table public.portfleet_state in share row exclusive mode;
do $$ begin
 if exists(select 1 from public.portfleet_state s left join portfleet_v2.projection_status p on p.owner_id=s.owner_id
 where p.state is distinct from 'ready' or p.projected_revision is distinct from s.revision)
 then raise exception 'PROJECTION_NOT_READY';end if;
end $$;

create or replace function portfleet_v2.source_projection_after_write()
returns trigger language plpgsql security invoker set search_path='' as $$
begin
 if portfleet_v2.refresh_projection(new.owner_id) is distinct from 'ready' then
   raise exception 'PROJECTION_VALIDATION_FAILED' using errcode='22023';
 end if;
 return new;
end $$;
revoke all on function portfleet_v2.source_projection_after_write() from public,anon,authenticated;

create or replace function public.portfleet_save(p_expected bigint,p_snapshot jsonb)
returns bigint language plpgsql security definer set search_path='' as $$
declare v_owner uuid:=auth.uid(); v_revision bigint; v_current jsonb; v_result bigint;
begin
 if v_owner is null or not exists(select 1 from public.portfleet_owner o where o.user_id=v_owner) then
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
 if v_revision-1=p_expected and v_current=p_snapshot then
  if not exists(select 1 from portfleet_v2.projection_status p where p.owner_id=v_owner and p.state='ready' and p.source_revision=v_revision and p.projected_revision=v_revision) then
   raise exception 'PROJECTION_NOT_READY' using errcode='40001';
  end if;
  return v_revision;
 end if;
 if v_revision is distinct from p_expected then raise exception 'REVISION_CONFLICT' using errcode='40001';end if;
 update public.portfleet_state set revision=revision+1,snapshot=p_snapshot,updated_at=now()
 where owner_id=v_owner and revision=p_expected returning revision into v_result;
 if v_result is null then raise exception 'REVISION_CONFLICT' using errcode='40001';end if;
 return v_result;
end $$;
revoke all on function public.portfleet_save(bigint,jsonb) from public,anon,authenticated;
grant execute on function public.portfleet_save(bigint,jsonb) to authenticated;
notify pgrst,'reload schema';
commit;

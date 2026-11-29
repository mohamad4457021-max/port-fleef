-- Phase 2: verify a current Supabase Auth session on every existing
-- guarded application read and write. No changes to Auth account settings,
-- no user/session mutations, no client-supplied session identifiers.
begin;
set local lock_timeout='5s';

-- Safe parser for a claim from the validated JWT, not from request parameters.
create function portfleet_guard.session_uuid(p_claim text)
returns uuid language sql immutable security invoker set search_path='' as $$
 select case when p_claim ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' then p_claim::uuid else null::uuid end
$$;
revoke all on function portfleet_guard.session_uuid(text) from public,anon,authenticated;

-- Existing account_active grants are retained for existing RLS policies.
-- The server checks that the session belongs to the actual JWT subject.
-- A deleted session or one with an expired not_after fails closed.
create or replace function portfleet_guard.account_active()
returns boolean language sql stable security definer set search_path='' as $$
 select exists(
  select 1 from auth.users u join auth.sessions s on s.user_id=u.id
  where u.id=(select auth.uid())
    and s.id=portfleet_guard.session_uuid((select auth.jwt())->>'session_id')
    and u.email_confirmed_at is not null and not u.is_anonymous and u.deleted_at is null
    and (u.banned_until is null or u.banned_until<=now())
    and (s.not_after is null or s.not_after>now())
 )
$$;
revoke all on function portfleet_guard.account_active() from public,anon,authenticated;
grant execute on function portfleet_guard.account_active() to authenticated;

-- Preserve the single authoritative ACL and share lock during a staff operation.
create or replace function portfleet_v2.staff_permission()
returns setof public.portfleet_staff_access language sql security invoker set search_path='' as $$
 select a.* from public.portfleet_staff_access a
 where a.user_id=auth.uid() and a.enabled and portfleet_guard.account_active()
 for share of a
$$;
revoke all on function portfleet_v2.staff_permission() from public,anon,authenticated;

-- Ensure all intended RPCs still route through the guarded helpers.
do $$
begin
 if (select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
 where n.nspname='public' and p.proname like 'portfleet_%'
 and has_function_privilege('authenticated',p.oid,'EXECUTE'))<>15 then raise exception 'REVIEW_RPC_SURFACE_CHANGED';end if;
 if exists(select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace
 where n.nspname='public' and p.proname like 'portfleet_%' and has_function_privilege('authenticated',p.oid,'EXECUTE')
 and not (pg_get_functiondef(p.oid) ~ '(owner_active|account_active|staff_permission)\(\)')) then raise exception 'UNGUARDED_RPC';end if;
 -- A legitimate owner session must already exist before installation.
 if not exists(select 1 from public.portfleet_owner o join auth.users u on u.id=o.user_id join auth.sessions s on s.user_id=u.id
 where u.email_confirmed_at is not null and not u.is_anonymous and u.deleted_at is null and (u.banned_until is null or u.banned_until<=now())
 and (s.not_after is null or s.not_after>now())) then raise exception 'NO_ELIGIBLE_OWNER_SESSION';end if;
end $$;
notify pgrst,'reload schema';
commit;

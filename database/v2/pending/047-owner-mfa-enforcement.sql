-- DRAFT ONLY: owner MFA gate. Do not apply before owner enrollment, UI challenge,
-- sign-in/recovery rehearsal on a real device, and explicit deployment approval.
-- Not part of the automated workflow. No change to V1/V2 data or staff roles.
begin;
set local lock_timeout='5s';

-- Fail closed before changing anything if an owner lacks an enrolled TOTP
-- and an existing AAL2 session. This is necessary but not sufficient: the
-- operator must also have tested recovery and confirmed the new UI works.
do $gate$
begin
 if not exists(select 1 from public.portfleet_owner) then
   raise exception 'NO_OWNER';
 end if;
 if exists (
   select 1 from public.portfleet_owner o
   where not exists (
     select 1 from auth.mfa_factors f
     where f.user_id=o.user_id and f.status='verified' and f.factor_type='totp'
   ) or not exists (
     select 1 from auth.sessions s join auth.users u on u.id=s.user_id
     where s.user_id=o.user_id and s.aal='aal2'
       and (s.not_after is null or s.not_after>now())
       and u.email_confirmed_at is not null and not u.is_anonymous
       and u.deleted_at is null and (u.banned_until is null or u.banned_until<=now())
   )
 ) then raise exception 'OWNER_MFA_NOT_READY'; end if;
end $gate$;

-- All existing owner RPCs and direct owner/state/personal SELECT policies
-- use account_active directly or through owner_active. Non-owner accounts
-- retain the existing session requirements. Client role metadata is ignored.
create or replace function portfleet_guard.account_active()
returns boolean language sql stable security definer set search_path='' as $$
 select exists(
  select 1 from auth.users u join auth.sessions s on s.user_id=u.id
  where u.id=(select auth.uid())
    and s.id=portfleet_guard.session_uuid((select auth.jwt())->>'session_id')
    and u.email_confirmed_at is not null and not u.is_anonymous and u.deleted_at is null
    and (u.banned_until is null or u.banned_until<=now())
    and (s.not_after is null or s.not_after>now())
    and (
      not exists(select 1 from public.portfleet_owner o where o.user_id=u.id)
      or (
        (select auth.jwt())->>'aal'='aal2' and s.aal='aal2'
        and exists(select 1 from auth.mfa_factors f where f.user_id=u.id
          and f.status='verified' and f.factor_type='totp')
      )
    )
 )
$$;
revoke all on function portfleet_guard.account_active() from public,anon,authenticated;
grant execute on function portfleet_guard.account_active() to authenticated;
notify pgrst,'reload schema';
-- Rollback plan: revert only account_active to its reviewed 043 definition;
-- keep session revocation and all ACL protections intact.
-- Deployment requires separate tests and operational authorization.
commit;

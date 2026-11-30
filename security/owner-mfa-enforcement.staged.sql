-- STAGED ONLY. Apply after deploying and verifying the owner TOTP UI.
-- The preflight refuses to activate unless the sole owner has a verified
-- TOTP factor and a live AAL2 session. No operational records are altered.
begin;
do $preflight$
begin
 if (select count(*) from public.portfleet_owner) <> 1 then
  raise exception 'MFA_ACTIVATION_REQUIRES_ONE_OWNER';
 end if;
 if not exists (
  select 1 from public.portfleet_owner o
  join auth.users u on u.id=o.user_id
  join auth.mfa_factors f on f.user_id=u.id
  join auth.sessions s on s.user_id=u.id
  where f.status='verified' and f.factor_type='totp' and s.aal='aal2'
  and u.email_confirmed_at is not null and u.deleted_at is null and not u.is_anonymous
  and (u.banned_until is null or u.banned_until<=now())
  and (s.not_after is null or s.not_after>now())
 ) then raise exception 'OWNER_MFA_ENROLLMENT_REQUIRED'; end if;
end $preflight$;

create or replace function portfleet_guard.owner_mfa_verified()
returns boolean
language sql stable security definer
set search_path to ''
as $function$
 select portfleet_guard.account_active()
  and coalesce((select auth.jwt())->>'aal'='aal2',false)
  and exists (
   select 1 from public.portfleet_owner o
   join auth.sessions s on s.user_id=o.user_id
   where o.user_id=(select auth.uid())
    and s.id=portfleet_guard.session_uuid((select auth.jwt())->>'session_id')
    and s.aal='aal2'
    and exists(select 1 from auth.mfa_factors f
     where f.user_id=o.user_id and f.status='verified' and f.factor_type='totp')
  )
$function$;
revoke all on function portfleet_guard.owner_mfa_verified() from public, anon, authenticated;
grant execute on function portfleet_guard.owner_mfa_verified() to authenticated;

create or replace function portfleet_guard.owner_active()
returns boolean language sql stable
set search_path to ''
as $function$
 select portfleet_guard.owner_mfa_verified()
$function$;

-- Preserve the existing identity-only owner_access policy: the UI must
-- identify the owner before enrollment or verification, not expose records.
alter policy portfleet_state_owner_read on public.portfleet_state
using (owner_id=(select auth.uid()) and (select portfleet_guard.owner_mfa_verified()));
commit;

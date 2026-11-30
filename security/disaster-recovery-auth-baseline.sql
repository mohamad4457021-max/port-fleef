-- Read-only verification, run before backup and again on the isolated restored server.
-- Returns aggregate counts and a catalog fingerprint; never returns credentials or tokens.
begin read only;
select jsonb_build_object(
 'accounts',(select count(*) from auth.users),
 'identity_records',(select count(*) from auth.identities),
 'verified_totp',(select count(*) from auth.mfa_factors where status='verified' and factor_type='totp'),
 'owners',(select count(*) from public.portfleet_owner),
 'staff_permissions',(select count(*) from public.portfleet_staff_access),
 'staff_history',(select count(*) from public.portfleet_staff_history),
 'orphan_owner_links',(select count(*) from public.portfleet_owner o left join auth.users u on u.id=o.user_id where u.id is null),
 'orphan_staff_links',(select count(*) from public.portfleet_staff_access a left join auth.users u on u.id=a.user_id where u.id is null),
 'rls_disabled_public_tables',(select count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and c.relname like 'portfleet%' and c.relkind='r' and not c.relrowsecurity),
 'production_revision',(select max(revision) from public.portfleet_state),
 'active_native',(select count(*) from portfleet_v2.native_workspace where enabled)
) as baseline;
select count(*) as app_policies,
 encode(sha256(convert_to(coalesce(jsonb_agg(to_jsonb(p) order by schemaname,tablename,policyname),'[]'::jsonb)::text,'UTF8')),'hex') as policy_fingerprint
from pg_policies p where schemaname in ('portfleet_v2','portfleet_guard') or (schemaname='public' and tablename like 'portfleet%');
rollback;

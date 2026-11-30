-- STAGED. Owner-confirmed resolution of one ambiguous queued command.
-- Run after native-backup and native-release-gate. No client grant yet.
-- Reuses immutable receipts as tombstones, so a delayed submission cannot commit.
create function portfleet_v2.native_cancel_pending(u uuid,actor uuid,op uuid,p_expected bigint,p_action text,p_args jsonb)
returns jsonb language plpgsql set search_path to '' as $f$
declare w portfleet_v2.native_workspace%rowtype; receipt portfleet_v2.native_receipt%rowtype; original jsonb;
begin
 if u is null or actor is distinct from u or not exists(select 1 from public.portfleet_owner where user_id=u) then raise exception 'OWNER_REQUIRED' using errcode='42501';end if;
 if op is null or p_expected is null or p_expected<1 or p_action is null or p_action='pending.cancel' or jsonb_typeof(p_args) is distinct from 'object' or octet_length(p_args::text)>3145728 then raise exception 'INVALID_PENDING' using errcode='22023';end if;
 select * into w from portfleet_v2.native_workspace where owner_id=u and enabled for update;
 if not found then raise exception 'NATIVE_NOT_ENABLED' using errcode='55000';end if;
 if p_expected>w.revision then raise exception 'REVISION_CONFLICT' using errcode='40001';end if;
 original:=jsonb_build_object('expected',p_expected,'action',p_action,'arguments',p_args);
 select * into receipt from portfleet_v2.native_receipt where owner_id=u and operation_id=op;
 if found then
  if receipt.actor_id=actor and receipt.action='pending.cancel' and receipt.arguments=original then return jsonb_build_object('status','cancelled','revision',receipt.resulting_revision);end if;
  if receipt.actor_id=actor and receipt.action=p_action and receipt.expected_revision=p_expected and receipt.arguments=p_args then return jsonb_build_object('status','committed','revision',receipt.resulting_revision);end if;
  raise exception 'OPERATION_ID_REUSE' using errcode='22023';
 end if;
 update portfleet_v2.native_workspace set revision=w.revision+1 where owner_id=u;
 insert into portfleet_v2.native_receipt(owner_id,operation_id,actor_id,expected_revision,resulting_revision,action,arguments) values(u,op,actor,w.revision,w.revision+1,'pending.cancel',original);
 return jsonb_build_object('status','cancelled','revision',w.revision+1);
end $f$;
create function public.portfleet_native_cancel_pending(p_operation uuid,p_expected bigint,p_action text,p_arguments jsonb)
returns jsonb language plpgsql security definer set search_path to '' as $f$
begin
 if not portfleet_guard.native_backup_mfa() then raise exception 'OWNER_MFA_REQUIRED' using errcode='42501';end if;
 return portfleet_v2.native_cancel_pending(auth.uid(),auth.uid(),p_operation,p_expected,p_action,p_arguments);
end $f$;
revoke all on function portfleet_v2.native_cancel_pending(uuid,uuid,uuid,bigint,text,jsonb),public.portfleet_native_cancel_pending(uuid,bigint,text,jsonb) from public,anon,authenticated;

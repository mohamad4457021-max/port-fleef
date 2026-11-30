-- 019: new staged assignments and end of legacy/new assignments. Owner only.
-- No updates to the baseline or to live vehicle status.
begin;
alter table portfleet_v2.server_audit drop constraint server_audit_action_check;
alter table portfleet_v2.server_audit add constraint server_audit_action_check check(action in
 ('fuel.post','inventory.post','access.set','maintenance.advance','request.decide','crane.register','trip.move','assignment.create','assignment.end'));
create table portfleet_v2.assignment_new (
 owner_id uuid not null references portfleet_v2.api_workspace(owner_id),
 operation_id uuid not null,sequence_no bigint not null check(sequence_no>0),
 asset_id text not null,holder text not null,decision text not null,assigned_on date not null,
 quota numeric not null check(quota>=0 and quota::text not in ('NaN','Infinity','-Infinity')),
 actor_id uuid not null,occurred_at timestamptz not null default clock_timestamp(),
 primary key(owner_id,operation_id),unique(owner_id,sequence_no),
 foreign key(owner_id,asset_id) references portfleet_v2.assets(owner_id,record_id)
);
create table portfleet_v2.assignment_end (
 owner_id uuid not null references portfleet_v2.api_workspace(owner_id),
 operation_id uuid not null,sequence_no bigint not null check(sequence_no>0),
 assignment_id text not null,returned_on date not null,actor_id uuid not null,
 occurred_at timestamptz not null default clock_timestamp(),
 primary key(owner_id,operation_id),unique(owner_id,sequence_no),unique(owner_id,assignment_id)
);
alter table portfleet_v2.assignment_new enable row level security;
alter table portfleet_v2.assignment_end enable row level security;
revoke all on portfleet_v2.assignment_new,portfleet_v2.assignment_end from public,anon,authenticated;
create index assignment_new_asset_idx on portfleet_v2.assignment_new(owner_id,asset_id,assigned_on);
create trigger assignment_new_append_only before update or delete or truncate on portfleet_v2.assignment_new
 for each statement execute function portfleet_v2.reject_audit_mutation();
create trigger assignment_end_append_only before update or delete or truncate on portfleet_v2.assignment_end
 for each statement execute function portfleet_v2.reject_audit_mutation();
create function portfleet_v2.effective_assignments(p_owner uuid)
returns table(assignment_id text,asset_id text,assigned_on date,returned_on date)
language sql stable security invoker set search_path='' as $$
 select a.record_id,a.asset_id,a.assigned_on,coalesce(a.returned_on,e.returned_on)
 from portfleet_v2.assignments a left join portfleet_v2.assignment_end e
 on e.owner_id=a.owner_id and e.assignment_id=a.record_id where a.owner_id=p_owner
 union all
 select a.operation_id::text,a.asset_id,a.assigned_on,e.returned_on
 from portfleet_v2.assignment_new a left join portfleet_v2.assignment_end e
 on e.owner_id=a.owner_id and e.assignment_id=a.operation_id::text where a.owner_id=p_owner
$$;
revoke all on function portfleet_v2.effective_assignments(uuid) from public,anon,authenticated;
create function portfleet_v2_api.create_assignment(p_owner uuid,p_operation uuid,p_asset text,p_holder text,p_decision text,p_date date,p_quota numeric)
returns bigint language plpgsql security definer set search_path='' as $$
declare v_actor uuid;v_old portfleet_v2.assignment_new%rowtype;v_seq bigint;
begin
 v_actor:=portfleet_v2.lock_operation_workspace(p_owner);
 if p_operation is null or p_asset is null or btrim(p_asset)=''
 or p_holder is null or btrim(p_holder)='' or char_length(p_holder)>200
 or p_decision is null or btrim(p_decision)='' or char_length(p_decision)>200
 or p_date is null or not isfinite(p_date) or p_date>(now() at time zone 'Asia/Damascus')::date
 or p_quota is null or p_quota<0 or p_quota::text in ('NaN','Infinity','-Infinity')
 then raise exception 'INVALID_ASSIGNMENT' using errcode='22023';end if;
 select * into v_old from portfleet_v2.assignment_new where owner_id=p_owner and operation_id=p_operation;
 if found then
  if v_old.asset_id is distinct from p_asset or v_old.holder is distinct from p_holder or v_old.decision is distinct from p_decision
  or v_old.assigned_on is distinct from p_date or v_old.quota is distinct from p_quota or v_old.actor_id is distinct from v_actor
  then raise exception 'IDEMPOTENCY_CONFLICT' using errcode='22023';end if;
  return v_old.sequence_no;
 end if;
 if exists(select 1 from portfleet_v2.assignments where owner_id=p_owner and record_id=p_operation::text) then
  raise exception 'ASSIGNMENT_ID_COLLISION' using errcode='22023';end if;
 if not exists(select 1 from portfleet_v2.assets a where a.owner_id=p_owner and a.record_id=p_asset
  and a.kind='سيارة مخصصة' and a.status='جاهزة' and a.safe='نعم')
 or exists(select 1 from portfleet_v2.work w where w.owner_id=p_owner and w.asset_id=p_asset
 and portfleet_v2.effective_work_status(p_owner,w.record_id)<>'مغلق')
 then raise exception 'VEHICLE_NOT_READY' using errcode='22023';end if;
 -- A new open-ended interval must not overlap any existing assignment.
 if exists(select 1 from portfleet_v2.effective_assignments(p_owner) x where x.asset_id=p_asset
  and (x.returned_on is null or x.returned_on>p_date)) then
  raise exception 'ASSIGNMENT_OVERLAP' using errcode='22023';end if;
 select coalesce(max(sequence_no),0)+1 into v_seq from portfleet_v2.assignment_new where owner_id=p_owner;
 insert into portfleet_v2.assignment_new(owner_id,operation_id,sequence_no,asset_id,holder,decision,assigned_on,quota,actor_id)
 values(p_owner,p_operation,v_seq,p_asset,p_holder,p_decision,p_date,p_quota,v_actor);
 insert into portfleet_v2.server_audit(owner_id,actor_id,action,operation_id,sequence_no,detail)
 values(p_owner,v_actor,'assignment.create',p_operation,v_seq,jsonb_build_object('asset',p_asset,'holder',p_holder,'decision',p_decision,'date',p_date,'quota',p_quota));
 return v_seq;
end; $$;
create function portfleet_v2_api.end_assignment(p_owner uuid,p_operation uuid,p_assignment text,p_returned date)
returns bigint language plpgsql security definer set search_path='' as $$
declare v_actor uuid;v_old portfleet_v2.assignment_end%rowtype;v_r record;v_seq bigint;
begin
 v_actor:=portfleet_v2.lock_operation_workspace(p_owner);
 if p_operation is null or p_assignment is null or btrim(p_assignment)='' or p_returned is null or not isfinite(p_returned)
 or p_returned>(now() at time zone 'Asia/Damascus')::date then raise exception 'INVALID_ASSIGNMENT_END' using errcode='22023';end if;
 select * into v_old from portfleet_v2.assignment_end where owner_id=p_owner and operation_id=p_operation;
 if found then
  if v_old.assignment_id is distinct from p_assignment or v_old.returned_on is distinct from p_returned or v_old.actor_id is distinct from v_actor
  then raise exception 'IDEMPOTENCY_CONFLICT' using errcode='22023';end if;
  return v_old.sequence_no;
 end if;
 select * into v_r from portfleet_v2.effective_assignments(p_owner) where assignment_id=p_assignment;
 if not found then raise exception 'ASSIGNMENT_NOT_FOUND' using errcode='22023';end if;
 if v_r.returned_on is not null then raise exception 'ASSIGNMENT_ALREADY_ENDED' using errcode='40001';end if;
 if p_returned<v_r.assigned_on then raise exception 'RETURN_BEFORE_ASSIGNMENT' using errcode='22023';end if;
 select coalesce(max(sequence_no),0)+1 into v_seq from portfleet_v2.assignment_end where owner_id=p_owner;
 insert into portfleet_v2.assignment_end(owner_id,operation_id,sequence_no,assignment_id,returned_on,actor_id)
 values(p_owner,p_operation,v_seq,p_assignment,p_returned,v_actor);
 insert into portfleet_v2.server_audit(owner_id,actor_id,action,operation_id,sequence_no,detail)
 values(p_owner,v_actor,'assignment.end',p_operation,v_seq,jsonb_build_object('assignment',p_assignment,'asset',v_r.asset_id,'returned',p_returned));
 return v_seq;
end; $$;
revoke all on function portfleet_v2_api.create_assignment(uuid,uuid,text,text,text,date,numeric),portfleet_v2_api.end_assignment(uuid,uuid,text,date) from public,anon,authenticated;
grant execute on function portfleet_v2_api.create_assignment(uuid,uuid,text,text,text,date,numeric),portfleet_v2_api.end_assignment(uuid,uuid,text,date) to authenticated;
commit;

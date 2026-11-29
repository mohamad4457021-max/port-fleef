-- Oil schedule and direct operating cost read engine (V1 authoritative).
-- No separate operational write path. Fuel cost is unknown unless an issue
-- explicitly carries a numeric unitCost. No currency conversion or full GL.
begin;
set local lock_timeout='5s';
lock table public.portfleet_state in share row exclusive mode;
create index oils_asset_type_latest_idx on portfleet_v2.oils(owner_id,asset_id,oil_type,changed_on desc,meter desc,source_position desc);

create function portfleet_guard.oil_cost_after_write()
returns trigger language plpgsql security invoker set search_path='' as $$
declare prior jsonb:='{}'::jsonb;
begin
 if tg_op='UPDATE' then prior:=old.snapshot;end if;
 -- Existing movement payloads are immutable under the central guard.
 -- New oil entries may be in offline batches; compare against old committed
 -- records and against earlier new records of the same asset/type.
 if exists(
 select 1 from portfleet_v2.oils o
 where o.owner_id=new.owner_id
 and not exists(select 1 from jsonb_array_elements(coalesce(prior->'oils','[]'::jsonb)) x(v) where x.v->>'id'=o.record_id)
 and (o.oil_type not in ('زيت المحرك','زيت الهيدروليك','زيت ناقل الحركة','زيت آخر')
 or o.qty<=0 or o.interval_units<=0
 or exists(select 1 from jsonb_array_elements(coalesce(prior->'assets','[]'::jsonb)) a(v) where a.v->>'id'=o.asset_id and (a.v->>'meter')::numeric>o.meter)
 or exists(select 1 from jsonb_array_elements(coalesce(prior->'oils','[]'::jsonb)) x(v)
 where x.v->>'asset'=o.asset_id and x.v->>'oil'=o.oil_type
 and ((x.v->>'date')::date>o.changed_on or (x.v->>'meter')::numeric>o.meter))
 or exists(select 1 from portfleet_v2.oils p where p.owner_id=o.owner_id and p.asset_id=o.asset_id and p.oil_type=o.oil_type
 and p.record_id<>o.record_id and (p.changed_on<o.changed_on or (p.changed_on=o.changed_on and p.source_position<o.source_position)) and p.meter>o.meter)))
 then raise exception 'CENTRAL_OIL_SEQUENCE_INVALID' using errcode='22023';end if;
 -- Optional future fuel valuation, explicit per issue only; no inferred price.
 if exists(select 1 from portfleet_v2.fuel f where f.owner_id=new.owner_id and f.payload ? 'unitCost'
 and (f.kind<>'صرف' or jsonb_typeof(f.payload->'unitCost') is distinct from 'number'
 or case when jsonb_typeof(f.payload->'unitCost')='number' then (f.payload->>'unitCost')::numeric<0 else false end))
 then raise exception 'CENTRAL_FUEL_PRICE_INVALID' using errcode='22023';end if;
 return new;
end $$;
revoke all on function portfleet_guard.oil_cost_after_write() from public,anon,authenticated;
create trigger portfleet_zx_oil_cost after insert or update of snapshot,revision on public.portfleet_state
for each row execute function portfleet_guard.oil_cost_after_write();

-- Private read functions; require a current reconciled projection. Source row
-- share lock ensures all report sections use one committed revision.
create function portfleet_v2.require_current_projection(p_owner uuid)
returns bigint language plpgsql security invoker set search_path='' as $$
declare r bigint;
begin
 select revision into r from public.portfleet_state where owner_id=p_owner for share;
 if r is null or not exists(select 1 from portfleet_v2.projection_status p where p.owner_id=p_owner
 and p.state='ready' and p.source_revision=r and p.projected_revision=r)
 or not exists(select 1 from portfleet_v2.workspace w where w.owner_id=p_owner and w.source_revision=r)
 then raise exception 'REPORT_PROJECTION_NOT_READY' using errcode='40001';end if;
 return r;
end $$;
revoke all on function portfleet_v2.require_current_projection(uuid) from public,anon,authenticated;

create function portfleet_v2.oil_service_schedule(p_owner uuid,p_day date default (now() at time zone 'Asia/Damascus')::date)
returns table(source_revision bigint,asset_id text,asset_code text,oil_type text,last_change date,last_meter numeric,current_meter numeric,next_meter numeric,next_date date,remaining_units numeric,service_state text)
language plpgsql security invoker set search_path='' as $$
declare rev bigint;
begin
 if p_day is null or not isfinite(p_day) then raise exception 'INVALID_REPORT_DATE' using errcode='22023';end if;
 rev:=portfleet_v2.require_current_projection(p_owner);
 return query
 with latest as (
 select distinct on (o.asset_id,o.oil_type) o.asset_id,o.oil_type,o.changed_on,o.meter,o.interval_units,
 nullif(o.payload->>'nextDate','')::date as due
 from portfleet_v2.oils o where o.owner_id=p_owner
 order by o.asset_id,o.oil_type,o.changed_on desc,o.meter desc,o.source_position desc
 ), calc as (
 select l.*,a.code,a.meter as actual,l.meter+l.interval_units-a.meter as left_units
 from latest l join portfleet_v2.assets a on a.owner_id=p_owner and a.record_id=l.asset_id
 )
 select rev,c.asset_id,c.code,c.oil_type,c.changed_on,c.meter,c.actual,c.meter+c.interval_units,c.due,c.left_units,
 case when c.left_units<=0 or c.due<=p_day then 'مستحق'
 when c.left_units<=c.interval_units*0.1 or c.due<=p_day+30 then 'قريب' else 'ضمن الموعد' end
 from calc c order by c.code,c.oil_type;
end $$;
revoke all on function portfleet_v2.oil_service_schedule(uuid,date) from public,anon,authenticated;

create function portfleet_v2.asset_direct_cost_report(p_owner uuid,p_from date default null,p_to date default null)
returns table(source_revision bigint,asset_id text,asset_code text,asset_type text,fuel_litres numeric,unpriced_fuel_litres numeric,priced_fuel_cost numeric,parts_cost numeric,work_cost numeric,oil_cost numeric,recorded_cost_subtotal numeric,all_fuel_priced boolean)
language plpgsql security invoker set search_path='' as $$
declare rev bigint;
begin
 if (p_from is not null and not isfinite(p_from)) or (p_to is not null and not isfinite(p_to)) or (p_from is not null and p_to is not null and p_from>p_to) then
 raise exception 'INVALID_REPORT_RANGE' using errcode='22023';end if;
 rev:=portfleet_v2.require_current_projection(p_owner);
 return query
 with f as (
 select x.asset_id,sum(x.qty) litres,
 sum(case when jsonb_typeof(x.payload->'unitCost')='number' then 0 else x.qty end) unpriced,
 sum(case when jsonb_typeof(x.payload->'unitCost')='number' then x.qty*(x.payload->>'unitCost')::numeric else 0 end) priced
 from portfleet_v2.fuel x where x.owner_id=p_owner and x.kind='صرف'
 and (p_from is null or x.movement_date>=p_from) and (p_to is null or x.movement_date<=p_to) group by x.asset_id
 ), m as (
 select w.asset_id,sum(x.qty*x.unit_cost) amount from portfleet_v2.moves x
 join portfleet_v2.work w on w.owner_id=x.owner_id and w.record_id=x.work_id
 where x.owner_id=p_owner and x.kind='صرف'
 and (p_from is null or x.movement_date>=p_from) and (p_to is null or x.movement_date<=p_to) group by w.asset_id
 ), w as (
 select x.asset_id,sum(x.cost) amount from portfleet_v2.work x where x.owner_id=p_owner
 and (p_from is null or x.work_date>=p_from) and (p_to is null or x.work_date<=p_to) group by x.asset_id
 ), o as (
 select x.asset_id,sum(x.cost) amount from portfleet_v2.oils x where x.owner_id=p_owner
 and (p_from is null or x.changed_on>=p_from) and (p_to is null or x.changed_on<=p_to) group by x.asset_id
 )
 select rev,a.record_id,a.code,a.kind,coalesce(f.litres,0),coalesce(f.unpriced,0),coalesce(f.priced,0),
 coalesce(m.amount,0),coalesce(w.amount,0),coalesce(o.amount,0),
 coalesce(f.priced,0)+coalesce(m.amount,0)+coalesce(w.amount,0)+coalesce(o.amount,0),
 coalesce(f.unpriced,0)=0
 from portfleet_v2.assets a left join f on f.asset_id=a.record_id left join m on m.asset_id=a.record_id
 left join w on w.asset_id=a.record_id left join o on o.asset_id=a.record_id
 where a.owner_id=p_owner order by a.code;
end $$;
revoke all on function portfleet_v2.asset_direct_cost_report(uuid,date,date) from public,anon,authenticated;
commit;

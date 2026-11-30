-- STAGED ONLY. Apply after independent integration and access-control testing.
-- Preserve old snapshot ceiling. New endpoint is not granted to authenticated yet.
create or replace function portfleet_v2.apply_snapshot_patch(base jsonb, patch jsonb)
returns jsonb language plpgsql set search_path to '' as $fn$
declare k text; p jsonb; a jsonb; result jsonb:=base; final_rows jsonb; wanted bigint; actual bigint;
 allowed constant text[]:=array['assets','staff','requests','assignments','cranes','fuel','work','plans','parts','moves','oils','audit'];
begin
 if jsonb_typeof(base) is distinct from 'object' or base->'version' is distinct from '1'::jsonb
 or jsonb_typeof(patch) is distinct from 'object' or patch->'version' is distinct from '1'::jsonb
 or jsonb_typeof(patch->'sections') is distinct from 'object'
 or (patch-array['version','sections'])<>'{}'::jsonb or octet_length(patch::text)>262144
 then raise exception 'INVALID_PATCH' using errcode='22023'; end if;
 for k,p in select key,value from jsonb_each(patch->'sections') loop
  if not k=any(allowed) or jsonb_typeof(base->k) is distinct from 'array'
  or jsonb_typeof(p) is distinct from 'object' or (p-array['remove','upsert','prepend','order'])<>'{}'::jsonb
  or jsonb_typeof(p->'remove') is distinct from 'array' or jsonb_typeof(p->'upsert') is distinct from 'array'
  or jsonb_typeof(p->'prepend') is distinct from 'array' or (p?'order' and jsonb_typeof(p->'order') is distinct from 'array')
  then raise exception 'INVALID_PATCH_SECTION' using errcode='22023'; end if;
  a:=base->k;
  if exists(select 1 from jsonb_array_elements(p->'upsert') v where jsonb_typeof(v) is distinct from 'object' or jsonb_typeof(v->'id') is distinct from 'string' or btrim(v->>'id')='')
   or exists(select 1 from jsonb_array_elements(p->'upsert') v group by v->>'id' having count(*)>1)
   or exists(select 1 from jsonb_array_elements(a) v where jsonb_typeof(v->'id') is distinct from 'string' or btrim(v->>'id')='')
   or exists(select 1 from jsonb_array_elements(a) v group by v->>'id' having count(*)>1)
  then raise exception 'INVALID_PATCH_ID' using errcode='22023';end if;
  if exists(select 1 from jsonb_array_elements(p->'remove') v where jsonb_typeof(v) is distinct from 'string' or btrim(v#>>'{}')='')
   or exists(select 1 from jsonb_array_elements(p->'prepend') v where jsonb_typeof(v) is distinct from 'string' or btrim(v#>>'{}')='')
   or exists(select 1 from jsonb_array_elements(coalesce(p->'order','[]')) v where jsonb_typeof(v) is distinct from 'string' or btrim(v#>>'{}')='')
   or exists(select 1 from jsonb_array_elements_text(p->'remove') v group by v having count(*)>1)
   or exists(select 1 from jsonb_array_elements_text(p->'prepend') v group by v having count(*)>1)
   or exists(select 1 from jsonb_array_elements_text(coalesce(p->'order','[]')) v group by v having count(*)>1)
  then raise exception 'INVALID_PATCH_IDS' using errcode='22023';end if;
  if exists(select 1 from jsonb_array_elements_text(p->'remove') d(id) where not exists(select 1 from jsonb_array_elements(a) b(v) where b.v->>'id'=d.id) or exists(select 1 from jsonb_array_elements(p->'upsert') u(v) where u.v->>'id'=d.id))
   or exists(select 1 from jsonb_array_elements_text(p->'prepend') d(id) where exists(select 1 from jsonb_array_elements(a) b(v) where b.v->>'id'=d.id) or not exists(select 1 from jsonb_array_elements(p->'upsert') u(v) where u.v->>'id'=d.id))
  then raise exception 'INVALID_PATCH_CHANGE' using errcode='22023';end if;
  with old_rows as materialized (select v->>'id' id,v,ord from jsonb_array_elements(a) with ordinality x(v,ord)),
  incoming as materialized (select v->>'id' id,v,ord from jsonb_array_elements(p->'upsert') with ordinality x(v,ord)),
  removed as (select id from jsonb_array_elements_text(p->'remove') x(id)),
  head as (select id,ord from jsonb_array_elements_text(p->'prepend') with ordinality x(id,ord)),
  final_set as materialized (
    select o.id,coalesce(i.v,o.v) v,1 bucket,o.ord from old_rows o left join incoming i using(id) left join removed d using(id) where d.id is null
    union all
    select i.id,i.v,case when h.id is null then 2 else 0 end,coalesce(h.ord,i.ord) from incoming i left join old_rows o using(id) left join head h using(id) where o.id is null
  ), ordering as (select id,ord from jsonb_array_elements_text(coalesce(p->'order','[]')) with ordinality x(id,ord))
  select coalesce(jsonb_agg(f.v order by case when p?'order' then 0 else f.bucket end,case when p?'order' then z.ord else f.ord end),'[]'),count(*),count(z.id)
  into final_rows,wanted,actual from final_set f left join ordering z using(id);
  if p?'order' and (wanted<>actual or wanted<>jsonb_array_length(p->'order')) then raise exception 'INVALID_PATCH_ORDER' using errcode='22023';end if;
  result:=jsonb_set(result,array[k],final_rows,false);
 end loop;
 return result;
end $fn$;
revoke all on function portfleet_v2.apply_snapshot_patch(jsonb,jsonb) from public,anon,authenticated;

create or replace function public.portfleet_save_delta(p_expected bigint,p_patch jsonb)
returns bigint language plpgsql security definer set search_path to '' as $fn$
declare u uuid:=auth.uid(); r bigint; current_snapshot jsonb; base jsonb; candidate jsonb;
begin
 if not portfleet_guard.owner_active() then raise exception 'OWNER_REQUIRED' using errcode='42501';end if;
 if p_expected is null or p_expected<1 then raise exception 'INVALID_REVISION' using errcode='22023';end if;
 select revision,snapshot into r,current_snapshot from public.portfleet_state where owner_id=u for update;
 if not found or portfleet_v2.write_authority(u)<>'v2' then raise exception 'V2_MODE_REQUIRED' using errcode='55000';end if;
 if r=p_expected then base:=current_snapshot;
 elsif r-1=p_expected then select a.snapshot into base from public.portfleet_secure_archive a where a.owner_id=u and a.revision=p_expected;
 else raise exception 'REVISION_CONFLICT' using errcode='40001';end if;
 if base is null then raise exception 'REVISION_CONFLICT' using errcode='40001';end if;
 candidate:=portfleet_v2.apply_snapshot_patch(base,p_patch);
 -- Existing owner RPC checks all guards, snapshot size, transaction/revision and safe retry.
 if r=p_expected and candidate=current_snapshot then return r;end if;
 return public.portfleet_save(p_expected,candidate);
end $fn$;
revoke all on function public.portfleet_save_delta(bigint,jsonb) from public,anon,authenticated;

-- Read only a page of normalized rows, pinned to a revision. A changing revision
-- forces restart; never combine pages from two revisions. No access grant yet.
create or replace function public.portfleet_v2_page(p_revision bigint,p_section text,p_after bigint,p_limit integer)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare u uuid:=auth.uid(); r bigint; rows jsonb; next_after bigint;
begin
 if not portfleet_guard.owner_active() then raise exception 'OWNER_REQUIRED' using errcode='42501';end if;
 if p_revision is null or p_revision<1 or p_section is null or p_section<>all(array['assets','staff','requests','assignments','cranes','fuel','work','plans','parts','moves','oils','audit'])
 or p_after is null or p_after<0 or p_limit is null or p_limit<1 or p_limit>250 then raise exception 'INVALID_PAGE' using errcode='22023';end if;
 r:=portfleet_v2.require_current_projection(u);
 if r<>p_revision then raise exception 'REVISION_CONFLICT' using errcode='40001';end if;
 execute format('select coalesce(jsonb_agg(payload order by source_position),''[]''::jsonb),max(source_position) from (select payload,source_position from portfleet_v2.%I where owner_id=$1 and source_position>$2 order by source_position limit $3) p',p_section) into rows,next_after using u,p_after,p_limit;
 return jsonb_build_object('revision',r,'section',p_section,'rows',rows,'next_after',next_after);
end $fn$;
revoke all on function public.portfleet_v2_page(bigint,text,bigint,integer) from public,anon,authenticated;

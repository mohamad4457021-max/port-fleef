-- Staged candidate; do not deploy until validated.
CREATE OR REPLACE FUNCTION portfleet_v2.preflight_snapshot(s jsonb)
 RETURNS TABLE(section text, issue text, affected_count bigint)
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare k text; a jsonb;
begin
 if jsonb_typeof(s) is distinct from 'object' or s->'version' is distinct from '1'::jsonb then
   section:='snapshot';issue:='INVALID_VERSION_OR_SHAPE';affected_count:=1;return next;return;
 end if;
 foreach k in array array['assets','staff','parts','plans','work','requests','assignments','cranes','fuel','moves','oils','audit'] loop
   a:=s->k;
   section:=k;
   if jsonb_typeof(a) is distinct from 'array' then
     issue:='INVALID_SECTION';affected_count:=1;return next;continue;
   end if;
   select count(*) into affected_count from jsonb_array_elements(a) r(v)
     where jsonb_typeof(v) is distinct from 'object'
        or jsonb_typeof(v->'id') is distinct from 'string' or btrim(v->>'id')='';
   if affected_count>0 then issue:='INVALID_ID';return next;end if;
   select coalesce(sum(n-1),0)::bigint into affected_count from (
     select count(*) n from jsonb_array_elements(a) r(v)
     where jsonb_typeof(v->'id')='string' group by v->>'id' having count(*)>1
   ) d;
   if affected_count>0 then issue:='DUPLICATE_ID';return next;end if;
   if k in ('assets','staff','parts') then
     select count(*) into affected_count from jsonb_array_elements(a) r(v)
       where jsonb_typeof(v->'code') is distinct from 'string' or btrim(v->>'code')='';
     if affected_count>0 then issue:='MISSING_CODE';return next;end if;
     select coalesce(sum(n-1),0)::bigint into affected_count from (
       select count(*) n from jsonb_array_elements(a) r(v)
       where jsonb_typeof(v->'code')='string'
       group by lower(regexp_replace(btrim(translate(v->>'code','٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹','01234567890123456789')),'[[:space:]]+',' ','g'))
       having count(*)>1
     ) d;
     if affected_count>0 then issue:='DUPLICATE_CODE';return next;end if;
   end if;
 end loop;
 -- Validate numeric types and bounds without unsafe casts. Numeric strings are
 -- flagged for review because the current browser stores validated values as numbers.
 return query
 with specs(src,field,positive) as (values
 ('assets','meter',false),('assets','tank',false),('parts','qty',false),('parts','min',false),('parts','cost',false),
 ('plans','interval',true),('plans','last',false),('work','cost',false),('assignments','quota',false),
 ('cranes','work',false),('cranes','wait',false),('cranes','down',false),('cranes','tons',false),('cranes','fuel',false),
 ('fuel','qty',true),('fuel','meter',false),('moves','qty',true),('moves','cost',false),
 ('oils','meter',false),('oils','qty',true),('oils','interval',true),('oils','cost',false)
 ), bad as (
 select sp.src,sp.field,count(*) n from specs sp
 cross join lateral jsonb_array_elements(case when jsonb_typeof(s->sp.src)='array' then s->sp.src else '[]'::jsonb end) r(v)
 where case when jsonb_typeof(r.v->sp.field)='number'
   then (r.v->>sp.field)::numeric<0 or (sp.positive and (r.v->>sp.field)::numeric=0)
   else true end
 group by sp.src,sp.field
 )
 select src,('INVALID_NUMBER:'||field)::text,n from bad;
 -- Reference checks never cast historical values. Invalid arrays are reported above.
 return query
 with specs(src,field,target,required) as (values
 ('plans','asset','assets',true),('work','asset','assets',true),('work','plan','plans',false),
 ('requests','asset','assets',false),('requests','driver','staff',false),
 ('assignments','asset','assets',true),('cranes','asset','assets',true),
 ('cranes','operator','staff',true),('fuel','asset','assets',false),
 ('moves','part','parts',true),('moves','work','work',false),('oils','asset','assets',true)
 ), target_ids as materialized (
 select t.target, v->>'id' as id
 from (select distinct sp.target from specs sp) t
 cross join lateral jsonb_array_elements(case when jsonb_typeof(s->t.target)='array' then s->t.target else '[]'::jsonb end) x(v)
 where v->>'id' is not null
 ), references_to_check as materialized (
 select sp.src, sp.field, sp.target, sp.required, coalesce(r.v->>sp.field,'') as id
 from specs sp
 cross join lateral jsonb_array_elements(case when jsonb_typeof(s->sp.src)='array' then s->sp.src else '[]'::jsonb end) r(v)
 ), findings as (
 select r.src,r.field,count(*) n
 from references_to_check r
 where (r.required and r.id='')
 or (r.id<>'' and not exists (select 1 from target_ids t where t.target=r.target and t.id=r.id))
 group by r.src,r.field
 )
 select src,('MISSING_REFERENCE:'||field)::text,n from findings;
end; $function$;

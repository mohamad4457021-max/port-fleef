-- STAGED. Run in a transaction after delta-api.staged.sql; grant neither endpoint yet.
-- Read metadata and row counts without downloading the full compatibility snapshot.
create or replace function public.portfleet_v2_manifest()
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare u uuid:=auth.uid(); r bigint; s jsonb; mode text; counts jsonb:='{}'::jsonb; k text;
 sections constant text[]:=array['assets','staff','requests','assignments','cranes','fuel','work','plans','parts','moves','oils','audit'];
begin
 if not portfleet_guard.owner_active() then raise exception 'OWNER_REQUIRED' using errcode='42501';end if;
 if not exists(select 1 from public.portfleet_state where owner_id=u) then raise exception 'WORKSPACE_NOT_INITIALIZED' using errcode='55000';end if;
 r:=portfleet_v2.require_current_projection(u);
 mode:=portfleet_v2.write_authority(u);
 select snapshot into strict s from public.portfleet_state where owner_id=u and revision=r;
 foreach k in array sections loop
  counts:=jsonb_set(counts,array[k],to_jsonb(jsonb_array_length(s->k)),true);
 end loop;
 return jsonb_build_object('revision',r,'mode',mode,'metadata',s-sections,'counts',counts);
end $fn$;
revoke all on function public.portfleet_v2_manifest() from public,anon,authenticated;

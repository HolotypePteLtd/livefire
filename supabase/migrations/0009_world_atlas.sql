-- The PDS plotAtlas record is authoritative. An event invalidates cached
-- metadata even when two successful replacements are indexed out of order.
create or replace function public.world_announce_atlas(p_did text, p_i integer, p_j integer)
returns void language sql security definer set search_path = public as $$
  -- Sequence allocation must follow the same commit-order lock as claims and objects.
  select pg_advisory_xact_lock(7919, 1);
  insert into public.world_events (did, type, payload)
    select p_did, 'atlas', jsonb_build_object('plotI', p_i, 'plotJ', p_j)
    from public.world_plots where did = p_did and plot_i = p_i and plot_j = p_j;
$$;
revoke execute on function public.world_announce_atlas(text,integer,integer) from public, anon, authenticated;
grant execute on function public.world_announce_atlas(text,integer,integer) to service_role;

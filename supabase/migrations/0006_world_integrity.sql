-- 0006 — world index integrity (architecture review, phase 1)
--
-- Additive revision of the 0004 world functions. Fixes, per the review:
--
-- 1. ROW LOCKS: world_add_object now selects the plot row FOR UPDATE,
--    so the counter read + cap check + update serialize per plot.
-- 2. UNIQUENESS RACES: world_claim_plot's insert catches
--    unique_violation and surfaces the DOMAIN conflict code
--    (ok:false) instead of raising — the node maps it to 409.
-- 3. COMMITTED-PREFIX SEQ CONTRACT: every world append (claim and
--    object) takes a transaction-scoped advisory lock BEFORE the
--    event insert. Appends therefore serialize end-to-end — sequence
--    allocation, projection update and commit happen in the same
--    serialized order — so for readers, seq order == commit order.
--    A client paging `seq > after` can never skip a committed event
--    (a bigserial alone can allocate seq 5, let 6 commit first, and
--    strand 5 behind a reader that already saw 6).
--
-- The functions keep the same names, wire shapes and conflict codes;
-- 0004 remains the base, this file redefines the two mutators.

-- One lock class for the world event log (any constant works; it must
-- be identical in both functions below).
create or replace function public.world_claim_plot(
  p_did text,
  p_i integer,
  p_j integer,
  p_payload jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_seq bigint;
begin
  -- Serialize appends: seq allocation, the projection write and the
  -- commit all happen under this lock (released at commit), so seq
  -- order equals commit order for readers.
  perform pg_advisory_xact_lock(7919, 1);
  if exists (select 1 from public.world_plots k
             where k.plot_i = p_i and k.plot_j = p_j) then
    return jsonb_build_object('ok', false, 'code', 'plot_taken');
  end if;
  if exists (select 1 from public.world_plots k where k.did = p_did) then
    return jsonb_build_object('ok', false, 'code', 'already_own_plot');
  end if;
  begin
    insert into public.world_plots (plot_i, plot_j, did)
    values (p_i, p_j, p_did);
  exception
    when unique_violation then
      -- Lost a uniqueness race on (plot_i, plot_j) or (did): the plot
      -- is not claimable by this DID now — a domain conflict, never a
      -- raised error (the node answers 409).
      return jsonb_build_object('ok', false, 'code', 'plot_taken');
  end;
  insert into public.world_events (did, type, payload)
  values (p_did, 'claim', p_payload)
  returning seq into v_seq;
  return jsonb_build_object('ok', true, 'seq', v_seq);
end;
$$;

create or replace function public.world_add_object(
  p_did text,
  p_i integer,
  p_j integer,
  p_tris integer,
  p_payload jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  k public.world_plots%rowtype;
  v_seq bigint;
begin
  -- Serialize appends (committed-prefix contract, see above).
  perform pg_advisory_xact_lock(7919, 1);
  select * into k from public.world_plots
  where plot_i = p_i and plot_j = p_j
  for update;  -- counter read + cap check + update serialize per plot
  if not found then
    return jsonb_build_object('ok', false, 'code', 'not_found');
  end if;
  if k.did <> p_did then
    return jsonb_build_object('ok', false, 'code', 'not_owner');
  end if;
  if k.object_count + 1 > 200 then
    return jsonb_build_object('ok', false, 'code', 'object_limit');
  end if;
  if k.tri_count + p_tris > 100000 then
    return jsonb_build_object('ok', false, 'code', 'tri_limit');
  end if;
  update public.world_plots
  set object_count = k.object_count + 1,
      tri_count = k.tri_count + p_tris
  where plot_i = p_i and plot_j = p_j;
  insert into public.world_events (did, type, payload)
  values (p_did, 'object', p_payload)
  returning seq into v_seq;
  return jsonb_build_object('ok', true, 'seq', v_seq);
end;
$$;

-- The lock grants are unchanged from 0004 (same function names and
-- signatures, so the existing REVOKE/GRANT still applies); restate
-- them for an operator who applies 0006 standalone.
revoke execute on function public.world_claim_plot(text, integer, integer, jsonb)
  from anon, authenticated, public;
grant execute on function public.world_claim_plot(text, integer, integer, jsonb)
  to service_role;
revoke execute on function public.world_add_object(text, integer, integer, integer, jsonb)
  from anon, authenticated, public;
grant execute on function public.world_add_object(text, integer, integer, integer, jsonb)
  to service_role;

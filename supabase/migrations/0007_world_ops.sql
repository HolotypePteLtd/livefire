-- 0007 — world operation keys (idempotent writes)
--
-- Architecture review §6 row 2: "PDS and index have independent
-- commits". Every world write now carries a client-supplied operation
-- id (also the deterministic atproto record rkey, so a retry after a
-- PDS-success/index-failure RECONCILES instead of duplicating). This
-- migration adds the dedup table and the op-key-aware mutators.
--
-- Semantics (identical in SQLite): inside the serialized mutation
-- transaction, a KNOWN operation key replays the original outcome
-- ({ok, seq, dedup: true}) without writing; a fresh one records
-- (op_key, seq) with its event in the same transaction. Same names,
-- wire shapes and conflict codes as 0004/0006 — p_op_key defaults to
-- '' (no dedup) for compatibility.

-- The op-key variants are new signatures; drop the 0004/0006-era
-- overloads so exactly one mutator shape exists.
drop function if exists public.world_claim_plot(text, integer, integer, jsonb);
drop function if exists
  public.world_add_object(text, integer, integer, integer, jsonb);

create table if not exists public.world_ops (
  op_key     text primary key,
  seq        bigint not null,
  created_at timestamptz not null default now()
);

comment on table public.world_ops is
  'Openfire world demo: idempotency keys — one row per committed '
  'world write; a retry with the same key replays the original event.';

create or replace function public.world_claim_plot(
  p_did text,
  p_i integer,
  p_j integer,
  p_payload jsonb,
  p_op_key text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_seq bigint;
  v_replay bigint;
begin
  perform pg_advisory_xact_lock(7919, 1);
  if length(p_op_key) > 0 then
    select seq into v_replay from public.world_ops
    where op_key = p_op_key;
    if v_replay is not null then
      return jsonb_build_object('ok', true, 'seq', v_replay, 'dedup', true);
    end if;
  end if;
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
      return jsonb_build_object('ok', false, 'code', 'plot_taken');
  end;
  insert into public.world_events (did, type, payload)
  values (p_did, 'claim', p_payload)
  returning seq into v_seq;
  if length(p_op_key) > 0 then
    insert into public.world_ops (op_key, seq) values (p_op_key, v_seq);
  end if;
  return jsonb_build_object('ok', true, 'seq', v_seq);
end;
$$;

create or replace function public.world_add_object(
  p_did text,
  p_i integer,
  p_j integer,
  p_tris integer,
  p_payload jsonb,
  p_op_key text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  k public.world_plots%rowtype;
  v_seq bigint;
  v_replay bigint;
begin
  perform pg_advisory_xact_lock(7919, 1);
  if length(p_op_key) > 0 then
    select seq into v_replay from public.world_ops
    where op_key = p_op_key;
    if v_replay is not null then
      return jsonb_build_object('ok', true, 'seq', v_replay, 'dedup', true);
    end if;
  end if;
  select * into k from public.world_plots
  where plot_i = p_i and plot_j = p_j
  for update;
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
  if length(p_op_key) > 0 then
    insert into public.world_ops (op_key, seq) values (p_op_key, v_seq);
  end if;
  return jsonb_build_object('ok', true, 'seq', v_seq);
end;
$$;

-- The single event at a seq (the dedup path's original outcome).
create or replace function public.world_event_at(p_seq bigint)
returns jsonb
language sql
security definer
set search_path = public
stable
as $$
  select jsonb_build_object(
      'seq', e.seq,
      'did', e.did,
      'type', e.type,
      'payload', e.payload,
      'createdAt', e.created_at
    )
  from public.world_events e
  where e.seq = p_seq;
$$;

-- The committed seq for an operation key (a route's retry check).
create or replace function public.world_op_seq(p_key text)
returns jsonb
language sql
security definer
set search_path = public
stable
as $$
  select jsonb_build_object('seq', o.seq)
  from public.world_ops o
  where o.op_key = p_key;
$$;

-- ---- RPC locks --------------------------------

revoke execute on function
  public.world_claim_plot(text, integer, integer, jsonb, text)
  from anon, authenticated, public;
grant execute on function
  public.world_claim_plot(text, integer, integer, jsonb, text)
  to service_role;

revoke execute on function
  public.world_add_object(text, integer, integer, integer, jsonb, text)
  from anon, authenticated, public;
grant execute on function
  public.world_add_object(text, integer, integer, integer, jsonb, text)
  to service_role;

revoke execute on function public.world_event_at(bigint)
  from anon, authenticated, public;
grant execute on function public.world_event_at(bigint)
  to service_role;

revoke execute on function public.world_op_seq(text)
  from anon, authenticated, public;
grant execute on function public.world_op_seq(text)
  to service_role;

revoke all on public.world_ops from anon, authenticated, public;
grant all on public.world_ops to service_role;

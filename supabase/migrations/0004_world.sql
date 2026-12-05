-- 0004 — world demo persistence (/v1/world/*)
--
-- The shared-world backend: plot claims (assignment map + per-plot
-- cap counters) and the indexed append-only event log the client
-- folds on join to replay the world's creation. Every mutation is a
-- single RPC that guards + writes + appends the event atomically.
--
-- Same conventions as 0001-0003: camelCase wire rows, SECURITY
-- DEFINER, restricted RPC grants (REVOKE anon/authenticated/
-- PUBLIC, GRANT service_role; tables locked too).

create table if not exists public.world_plots (
  plot_i       integer not null,
  plot_j       integer not null,
  did          text not null,
  claimed_at   timestamptz not null default now(),
  object_count bigint not null default 0,
  tri_count    bigint not null default 0,
  primary key (plot_i, plot_j)
);

comment on table public.world_plots is
  'Openfire world demo: one row per claimed plot — the assignment map '
  'plus the running object/triangle counters the per-plot caps enforce.';

create unique index if not exists world_plots_did_idx
  on public.world_plots (did);

create table if not exists public.world_events (
  seq        bigserial primary key,
  did        text not null,
  type       text not null,
  payload    jsonb not null,
  created_at timestamptz not null default now()
);

create index if not exists world_events_seq_idx
  on public.world_events (seq);

comment on table public.world_events is
  'Openfire world demo: append-only creation log (claim/object), '
  'served as the fold-on-join replay stream (/v1/world/events).';

-- ---- Functions (all SECURITY DEFINER, RPC-locked below) --------------------

create or replace function public._world_plot_row(
  p world_plots
)
returns jsonb
language sql
stable
as $$
  select jsonb_build_object(
      'plotI', p.plot_i,
      'plotJ', p.plot_j,
      'did', p.did,
      'claimedAt', p.claimed_at,
      'objectCount', p.object_count,
      'triCount', p.tri_count
    );
$$;

create or replace function public.world_plot_at(p_i integer, p_j integer)
returns jsonb
language sql
security definer
set search_path = public
stable
as $$
  select public._world_plot_row(k)
  from public.world_plots k
  where k.plot_i = p_i and k.plot_j = p_j;
$$;

create or replace function public.world_plot_of(p_did text)
returns jsonb
language sql
security definer
set search_path = public
stable
as $$
  select public._world_plot_row(k)
  from public.world_plots k
  where k.did = p_did;
$$;

create or replace function public.world_list_plots()
returns jsonb
language sql
security definer
set search_path = public
stable
as $$
  select coalesce(
    jsonb_agg(public._world_plot_row(k) order by k.plot_i, k.plot_j),
    '[]'::jsonb)
  from public.world_plots k;
$$;

-- Atomic claim: guard (plot free + did plotless), insert, event.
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
  if exists (select 1 from public.world_plots k
             where k.plot_i = p_i and k.plot_j = p_j) then
    return jsonb_build_object('ok', false, 'code', 'plot_taken');
  end if;
  if exists (select 1 from public.world_plots k where k.did = p_did) then
    return jsonb_build_object('ok', false, 'code', 'already_own_plot');
  end if;
  insert into public.world_plots (plot_i, plot_j, did)
  values (p_i, p_j, p_did);
  insert into public.world_events (did, type, payload)
  values (p_did, 'claim', p_payload)
  returning seq into v_seq;
  return jsonb_build_object('ok', true, 'seq', v_seq);
end;
$$;

-- Atomic object add: ownership + per-plot caps, counters, event.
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
  select * into k from public.world_plots
  where plot_i = p_i and plot_j = p_j;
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

-- The fold/replay stream: events strictly after p_after, oldest first.
create or replace function public.world_events_after(
  p_after bigint,
  p_limit integer default 100
)
returns jsonb
language sql
security definer
set search_path = public
stable
as $$
  select coalesce(
    jsonb_agg(jsonb_build_object(
        'seq', e.seq,
        'did', e.did,
        'type', e.type,
        'payload', e.payload,
        'createdAt', e.created_at
      ) order by e.seq),
    '[]'::jsonb)
  from (
    select * from public.world_events
    where seq > p_after
    order by seq
    limit greatest(1, least(p_limit, 1000))
  ) e;
$$;

-- ---- RPC locks --------------

revoke execute on function public.world_plot_at(integer, integer)
  from anon, authenticated, public;
grant execute on function public.world_plot_at(integer, integer)
  to service_role;

revoke execute on function public.world_plot_of(text)
  from anon, authenticated, public;
grant execute on function public.world_plot_of(text)
  to service_role;

revoke execute on function public.world_list_plots()
  from anon, authenticated, public;
grant execute on function public.world_list_plots()
  to service_role;

revoke execute on function public.world_claim_plot(text, integer, integer, jsonb)
  from anon, authenticated, public;
grant execute on function public.world_claim_plot(text, integer, integer, jsonb)
  to service_role;

revoke execute on function public.world_add_object(text, integer, integer, integer, jsonb)
  from anon, authenticated, public;
grant execute on function public.world_add_object(text, integer, integer, integer, jsonb)
  to service_role;

revoke execute on function public.world_events_after(bigint, integer)
  from anon, authenticated, public;
grant execute on function public.world_events_after(bigint, integer)
  to service_role;

revoke all on public.world_plots from anon, authenticated, public;
grant all on public.world_plots to service_role;

revoke all on public.world_events from anon, authenticated, public;
grant all on public.world_events to service_role;

-- 0008 — identity links: verified bluesky DID <-> guest DID
--
-- docs/identity.md → "Signing in with Bluesky" (linking option 1, the
-- auth shortcut). A bluesky DID that completed the node's OAuth panel
-- flow may be linked to ONE active guest device account; signing in
-- with that bluesky identity then resumes the guest DID (a gs_
-- session is minted for it; walls, world plots and records are
-- unchanged — the guest DID is the account).
--
-- Rows are NEVER deleted: re-pointing a bluesky DID (or moving a guest
-- to a new bluesky identity) RETIRES the old row (retired_at) and
-- inserts a new one, leaving the history for the later record
-- migration (a retired guest DID stays valid and keeps its records).
--
-- Link policy (mirrored in SQLite, node_store.dart):
-- - via 'device_key': the caller proved BOTH sides in-session — an
--   OAuth panel session for the bluesky DID and the guest's ES256
--   recovery-key assertion. Any active rows for EITHER side retire.
-- - via 'oauth_relink' (new-browser relink): only the OAuth identity
--   was proven, so it may only re-point a bluesky DID that is ALREADY
--   linked, and never onto a guest that is actively linked elsewhere
--   (guard code guest_linked_elsewhere).
--
-- Active-row uniqueness (partial unique indexes) is the concurrency
-- guard: two concurrent links for the same bluesky DID (or the same
-- guest) serialize through index insertion, and the loser receives
-- unique_violation → the domain code 'conflict' (the client retries).

create table if not exists public.identity_links (
  id            bigint generated always as identity primary key,
  bluesky_did   text not null,
  guest_did     text not null,
  verified_via  text not null
                check (verified_via in ('device_key', 'oauth_relink')),
  created_at    timestamptz not null default now(),
  retired_at    timestamptz
);

create unique index if not exists identity_links_bluesky_active
  on public.identity_links (bluesky_did)
  where retired_at is null;

create unique index if not exists identity_links_guest_active
  on public.identity_links (guest_did)
  where retired_at is null;

comment on table public.identity_links is
  'Openfire identity ladder: bluesky DID <-> guest DID links (auth '
  'shortcut). Rows are never deleted — re-pointing retires (retired_at) '
  'and inserts, preserving history for record migration.';

create or replace function public.panel_link_identity(
  p_bluesky_did text,
  p_guest_did text,
  p_via text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if p_via not in ('device_key', 'oauth_relink') then
    return jsonb_build_object('ok', false, 'code', 'invalid_via');
  end if;
  if p_via = 'oauth_relink' and exists (
    select 1 from public.identity_links l
    where l.retired_at is null
      and l.guest_did = p_guest_did
      and l.bluesky_did <> p_bluesky_did
  ) then
    return jsonb_build_object('ok', false, 'code', 'guest_linked_elsewhere');
  end if;

  -- Retire what this link replaces: always the bluesky DID's active
  -- row; additionally the guest's (device_key proves both sides).
  update public.identity_links
  set retired_at = now()
  where retired_at is null
    and (bluesky_did = p_bluesky_did
         or (p_via = 'device_key' and guest_did = p_guest_did));

  begin
    insert into public.identity_links (bluesky_did, guest_did, verified_via)
    values (p_bluesky_did, p_guest_did, p_via);
  exception
    when unique_violation then
      -- A concurrent link won one of the active slots.
      return jsonb_build_object('ok', false, 'code', 'conflict');
  end;
  return jsonb_build_object('ok', true);
end;
$$;

create or replace function public.panel_get_identity_link(
  p_bluesky_did text
)
returns jsonb
language sql
security definer
set search_path = public
stable
as $$
  select jsonb_build_object(
    'blueskyDid', l.bluesky_did,
    'guestDid', l.guest_did,
    'verifiedVia', l.verified_via,
    'createdAt', l.created_at
  )
  from public.identity_links l
  where l.retired_at is null and l.bluesky_did = p_bluesky_did
  limit 1
$$;

create or replace function public.panel_get_identity_link_of_guest(
  p_guest_did text
)
returns jsonb
language sql
security definer
set search_path = public
stable
as $$
  select jsonb_build_object(
    'blueskyDid', l.bluesky_did,
    'guestDid', l.guest_did,
    'verifiedVia', l.verified_via,
    'createdAt', l.created_at
  )
  from public.identity_links l
  where l.retired_at is null and l.guest_did = p_guest_did
  limit 1
$$;

-- Locks: the tables and RPCs are service-role only, exactly like the
-- guest credential and recovery key surfaces (0002/0003).
revoke all on public.identity_links from anon, authenticated, public;
grant all on public.identity_links to service_role;

revoke execute on function public.panel_link_identity(text, text, text)
  from anon, authenticated, public;
revoke execute on function public.panel_get_identity_link(text)
  from anon, authenticated, public;
revoke execute on function public.panel_get_identity_link_of_guest(text)
  from anon, authenticated, public;

grant execute on function public.panel_link_identity(text, text, text)
  to service_role;
grant execute on function public.panel_get_identity_link(text)
  to service_role;
grant execute on function public.panel_get_identity_link_of_guest(text)
  to service_role;

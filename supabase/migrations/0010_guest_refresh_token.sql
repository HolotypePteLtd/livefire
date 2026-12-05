-- 0010 — guest PDS access: refresh tokens + the key→DID lookup
-- (docs/identity.md → guest identity ladder; docs/guest_pds_access.md).
--
-- Recovery-before-mint: `/ident/device-account` looks a device's recovery
-- public key up by hash and returns the existing DID (after a signed
-- challenge) instead of minting a second one. Token handover: the node
-- keeps the PDS refresh JWT from account creation / the last re-issue so
-- it can hand the browser an access token for its OWN repo
-- (refreshSession), the password session and the admin password reset as
-- fallbacks. The refresh token is encrypted at rest by the node like the
-- password (CredentialCipher); the column holds ciphertext or ''.
--
-- Same conventions as 0001-0003: camelCase wire rows, SECURITY DEFINER,
-- RPC locks (REVOKE anon/authenticated/PUBLIC, GRANT service_role).

alter table public.guest_credentials
  add column if not exists refresh_token text not null default '';

comment on column public.guest_credentials.refresh_token is
  'Openfire guest identity ladder: the PDS refresh JWT (encrypted at rest '
  'by the node) used to re-issue the guest its own access token '
  '(refreshSession). Empty when none is held.';

-- Upsert: latest credentials win; the refresh token rotates with every
-- re-issue (create or replace changes the signature: 4 params now).
drop function if exists public.panel_upsert_guest_credential(text, text, text);
create or replace function public.panel_upsert_guest_credential(
  p_did text,
  p_handle text,
  p_password text,
  p_refresh_token text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row jsonb;
begin
  insert into public.guest_credentials (did, handle, password, refresh_token)
  values (p_did, p_handle, p_password, p_refresh_token)
  on conflict (did) do update set
    handle = excluded.handle,
    password = excluded.password,
    refresh_token = excluded.refresh_token,
    created_at = now()
  returning jsonb_build_object(
      'did', guest_credentials.did,
      'handle', guest_credentials.handle,
      'password', guest_credentials.password,
      'refreshToken', guest_credentials.refresh_token,
      'createdAt', guest_credentials.created_at
    )
    into v_row;
  return v_row;
end;
$$;

create or replace function public.panel_get_guest_credential(p_did text)
returns jsonb
language sql
security definer
set search_path = public
stable
as $$
  select jsonb_build_object(
      'did', c.did,
      'handle', c.handle,
      'password', c.password,
      'refreshToken', c.refresh_token,
      'createdAt', c.created_at
    )
  from public.guest_credentials c
  where c.did = p_did;
$$;

-- The DID whose recovery key hashes to p_pubkey_hash, or null: the
-- key→DID lookup behind recovery-before-mint.
create or replace function public.panel_did_for_recovery_key(p_pubkey_hash text)
returns jsonb
language sql
security definer
set search_path = public
stable
as $$
  select jsonb_build_object('did', k.did)
  from public.recovery_keys k
  where k.pubkey_hash = p_pubkey_hash
  limit 1;
$$;

-- ---- RPC locks --------

revoke execute on function
  public.panel_upsert_guest_credential(text, text, text, text)
  from anon, authenticated, public;
grant execute on function
  public.panel_upsert_guest_credential(text, text, text, text)
  to service_role;

revoke execute on function public.panel_did_for_recovery_key(text)
  from anon, authenticated, public;
grant execute on function public.panel_did_for_recovery_key(text)
  to service_role;

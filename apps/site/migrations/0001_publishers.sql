CREATE TABLE external_games (
  seq INTEGER PRIMARY KEY, did TEXT NOT NULL, rkey TEXT NOT NULL,
  UNIQUE (did, rkey)
);
CREATE TABLE publisher_accounts (
  id TEXT PRIMARY KEY, encrypted_key TEXT, did TEXT, handle TEXT, preferred_did TEXT
);
CREATE TABLE publisher_logins (
  provider TEXT NOT NULL, subject TEXT NOT NULL, account TEXT NOT NULL REFERENCES publisher_accounts(id),
  PRIMARY KEY(provider,subject)
);
CREATE TABLE publisher_sessions (
  token TEXT PRIMARY KEY, account TEXT NOT NULL REFERENCES publisher_accounts(id), expires INTEGER NOT NULL
);
CREATE INDEX publisher_sessions_expiry ON publisher_sessions(expires);
CREATE TABLE publisher_challenges (
  id TEXT PRIMARY KEY, provider TEXT NOT NULL, subject TEXT, source TEXT, verifier TEXT NOT NULL,
  attempts INTEGER NOT NULL DEFAULT 0, expires INTEGER NOT NULL, account TEXT, idea INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX publisher_challenges_expiry ON publisher_challenges(expires);

CREATE TABLE IF NOT EXISTS agent_handoffs (
  state TEXT PRIMARY KEY, issuer TEXT NOT NULL, poll_hash TEXT NOT NULL UNIQUE,
  expires INTEGER NOT NULL, result TEXT
);
CREATE INDEX IF NOT EXISTS agent_handoffs_expiry ON agent_handoffs(expires);

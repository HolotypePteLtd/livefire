CREATE TABLE asset_uploads (
  token_hash TEXT PRIMARY KEY, owner TEXT NOT NULL, plan TEXT NOT NULL, expires INTEGER NOT NULL
);
CREATE INDEX asset_upload_expiry ON asset_uploads(expires);
CREATE INDEX asset_upload_owner ON asset_uploads(owner);
-- Each reservation is reusable. Charge once per distinct item and publisher.
CREATE TABLE asset_storage (
  owner TEXT NOT NULL, key TEXT NOT NULL, charge INTEGER NOT NULL CHECK(charge >= 0),
  descriptor TEXT, PRIMARY KEY(owner,key)
);
CREATE TRIGGER asset_storage_quota BEFORE INSERT ON asset_storage
WHEN NOT EXISTS (SELECT 1 FROM asset_storage WHERE owner=NEW.owner AND key=NEW.key)
BEGIN
 SELECT CASE WHEN (SELECT COALESCE(SUM(charge),0) FROM asset_storage WHERE owner=NEW.owner)+NEW.charge>268435456
   THEN RAISE(ABORT,'publisher asset quota') END;
 SELECT CASE WHEN (SELECT COALESCE(SUM(charge),0) FROM asset_storage)+NEW.charge>4294967296
   THEN RAISE(ABORT,'service asset quota') END;
END;

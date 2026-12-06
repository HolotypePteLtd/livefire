const runtimeSchema = '''
PRAGMA journal_mode=WAL;
CREATE TABLE IF NOT EXISTS runtime_metrics(day INTEGER, label TEXT, status INTEGER, samples INTEGER, duration_us INTEGER, PRIMARY KEY(day,label,status));
CREATE TABLE IF NOT EXISTS bindings(
  scope TEXT, release TEXT, name TEXT, profile TEXT, credential BLOB,
  PRIMARY KEY(scope,release,name));
CREATE TABLE IF NOT EXISTS invocations(
  id TEXT PRIMARY KEY, scope TEXT, actor TEXT, fingerprint TEXT,
  started INTEGER, status INTEGER, result BLOB);
CREATE INDEX IF NOT EXISTS invocation_budget ON invocations(scope,started,actor);
CREATE TABLE IF NOT EXISTS jobs(
 id TEXT PRIMARY KEY, scope TEXT NOT NULL, release TEXT NOT NULL, actor TEXT NOT NULL,
 digest TEXT NOT NULL, created INTEGER NOT NULL, asynchronous INTEGER NOT NULL,
 status TEXT NOT NULL DEFAULT 'queued', step INTEGER NOT NULL DEFAULT 0,
 lease INTEGER NOT NULL DEFAULT 0, fence TEXT, cancel INTEGER NOT NULL DEFAULT 0,
 module TEXT NOT NULL, dispatch_input TEXT, args BLOB, checkpoint BLOB, result BLOB, code INTEGER, error TEXT);
CREATE INDEX IF NOT EXISTS jobs_ready ON jobs(status,lease,created);
CREATE INDEX IF NOT EXISTS jobs_budget ON jobs(scope,created,actor);
CREATE TABLE IF NOT EXISTS modules(digest TEXT PRIMARY KEY, wasm BLOB NOT NULL);
CREATE TABLE IF NOT EXISTS effects(job TEXT NOT NULL, step INTEGER NOT NULL, scope TEXT NOT NULL,
 started INTEGER NOT NULL, units INTEGER NOT NULL, digest TEXT NOT NULL, response BLOB,
 PRIMARY KEY(job,step));
CREATE INDEX IF NOT EXISTS effects_budget ON effects(scope,started);
CREATE TABLE IF NOT EXISTS private_state(scope TEXT, actor TEXT, name TEXT, version INTEGER,
 value BLOB, PRIMARY KEY(scope,actor,name));
CREATE TABLE IF NOT EXISTS authorities(scope TEXT PRIMARY KEY, private_key BLOB NOT NULL, did TEXT UNIQUE);
CREATE TABLE IF NOT EXISTS rule_grants(scope TEXT,release TEXT,PRIMARY KEY(scope,release));
CREATE TABLE IF NOT EXISTS write_grants(scope TEXT,release TEXT,collection TEXT, PRIMARY KEY(scope,release,collection));
CREATE TABLE IF NOT EXISTS rulings_budget(scope TEXT, actor TEXT, started INTEGER);
CREATE INDEX IF NOT EXISTS rulings_time ON rulings_budget(started);
''';

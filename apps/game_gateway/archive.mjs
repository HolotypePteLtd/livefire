import { fileCid, maxBuild } from "./manifest.mjs";
export class ReleaseArchive {
  constructor(db, limit = 1024 * 1024 * 1024) {
    this.db = db;
    this.limit = limit;
    this.writers = 0;
    db.exec(`PRAGMA foreign_keys=ON;
      CREATE TABLE IF NOT EXISTS releases(scope TEXT, key TEXT, manifest TEXT NOT NULL, files TEXT NOT NULL, expires INTEGER, PRIMARY KEY(scope,key));
      CREATE TABLE IF NOT EXISTS retained_files(scope TEXT, key TEXT, cid TEXT, bytes BLOB NOT NULL,
        PRIMARY KEY(scope,key,cid), FOREIGN KEY(scope,key) REFERENCES releases ON DELETE CASCADE);
      CREATE TABLE IF NOT EXISTS replay(scope TEXT,key TEXT,match TEXT,sequence INTEGER,receipt TEXT,
        PRIMARY KEY(scope,key,match,sequence), FOREIGN KEY(scope,key) REFERENCES releases ON DELETE CASCADE);
      CREATE TABLE IF NOT EXISTS retained_matches(scope TEXT,key TEXT,match TEXT,sequence INTEGER,status TEXT,
        PRIMARY KEY(scope,key,match), FOREIGN KEY(scope,key) REFERENCES releases ON DELETE CASCADE);`);
  }
  prune() {
    this.db.prepare("DELETE FROM releases WHERE expires<=?").run(Date.now());
  }
  get(scope, key) {
    this.prune();
    const row = this.db
      .prepare("SELECT manifest,files FROM releases WHERE scope=? AND key=?")
      .get(scope, key);
    return row
      ? { release: JSON.parse(row.manifest), files: JSON.parse(row.files) }
      : null;
  }
  bytes(scope, key, cid) {
    return this.db
      .prepare(
        "SELECT bytes FROM retained_files WHERE scope=? AND key=? AND cid=?",
      )
      .get(scope, key, cid)?.bytes;
  }
  async save(scope, key, release, load) {
    if (this.get(scope, key)?.release.cid === release.cid) return;
    if (this.writers >= 1)
      throw Error("Another release is being retained. Retry shortly.");
    this.writers++;
    try {
      const { files, cid } = await load();
      if (cid !== release.cid) throw Error("Release changed.");
      const blobs = new Map();
      let size = 0;
      for (const file of files) {
        const id = file.blob.ref.$link;
        if (blobs.has(id)) continue;
        size += file.blob.size;
        if (size > maxBuild) throw Error("Release exceeds archive limit.");
        const bytes = await load(file.path);
        if (bytes.length !== file.blob.size || (await fileCid(bytes)) !== id)
          throw Error("Release file unavailable.");
        blobs.set(id, bytes);
      }
      this.db.exec("BEGIN IMMEDIATE");
      try {
        if (
          this.db
            .prepare(
              "SELECT coalesce(sum(length(bytes)),0) AS n FROM retained_files",
            )
            .get().n +
            size >
          this.limit
        )
          throw Error("Archive capacity reached.");
        this.db
          .prepare("INSERT INTO releases VALUES(?,?,?,?,?)")
          .run(
            scope,
            key,
            JSON.stringify(release),
            JSON.stringify(files),
            Date.now() + 30 * 86400000,
          );
        const put = this.db.prepare(
          "INSERT INTO retained_files VALUES(?,?,?,?)",
        );
        for (const [id, bytes] of blobs) put.run(scope, key, id, bytes);
        this.db.exec("COMMIT");
      } catch (err) {
        this.db.exec("ROLLBACK");
        throw err;
      }
    } finally {
      this.writers--;
    }
  }
  // Persist a hold before dispatch. If confirmation is lost, expiry must
  // wait for redelivery of the same action or explicit operator reconciliation.
  hold(scope, key, request) {
    this.db
      .prepare(
        "INSERT OR IGNORE INTO retained_matches VALUES(?,?,?,-1,'pending')",
      )
      .run(scope, key, request);
    this.db
      .prepare("UPDATE releases SET expires=NULL WHERE scope=? AND key=?")
      .run(scope, key);
  }
  replay(scope, key, match, after) {
    return this.db
      .prepare(
        "SELECT receipt FROM replay WHERE scope=? AND key=? AND match=? AND sequence>? ORDER BY sequence LIMIT 20",
      )
      .all(scope, key, match, after)
      .map((row) => JSON.parse(row.receipt));
  }
  settle(scope, key, request, receipt, record) {
    this.db.exec("BEGIN IMMEDIATE");
    try {
      if (record)
        this.db
          .prepare("INSERT OR IGNORE INTO replay VALUES(?,?,?,?,?)")
          .run(
            scope,
            key,
            receipt.match.split("/").at(-1),
            receipt.sequence,
            JSON.stringify(record),
          );
      if (receipt)
        this.db
          .prepare(
            `INSERT INTO retained_matches VALUES(?,?,?,?,?) ON CONFLICT(scope,key,match)
        DO UPDATE SET sequence=excluded.sequence,status=excluded.status WHERE excluded.sequence>retained_matches.sequence`,
          )
          .run(scope, key, receipt.match, receipt.sequence, receipt.status);
      this.db
        .prepare(
          "DELETE FROM retained_matches WHERE scope=? AND key=? AND match=? AND status='pending'",
        )
        .run(scope, key, request);
      if (
        !this.db
          .prepare(
            "SELECT 1 FROM retained_matches WHERE scope=? AND key=? AND status!='closed' LIMIT 1",
          )
          .get(scope, key)
      )
        this.db
          .prepare(
            "UPDATE releases SET expires=coalesce(expires,?) WHERE scope=? AND key=?",
          )
          .run(Date.now() + 30 * 86400000, scope, key);
      this.db.exec("COMMIT");
    } catch (err) {
      this.db.exec("ROLLBACK");
      throw err;
    }
  }
  remove(scope, key) {
    this.db
      .prepare("DELETE FROM releases WHERE scope=? AND key=?")
      .run(scope, key);
  }
}

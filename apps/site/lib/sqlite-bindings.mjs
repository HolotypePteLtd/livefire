import { DatabaseSync } from "node:sqlite";
import { readFileSync, readdirSync } from "node:fs";

// Use the same handlers for SQLite on a self-hosted service and D1 on Pages.
export function openSiteDatabase(filename) {
  const db = new DatabaseSync(filename);
  db.exec("PRAGMA busy_timeout=5000; PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON");
  const migrations = new URL("../migrations/", import.meta.url);
  db.exec("BEGIN IMMEDIATE");
  try {
    db.exec("CREATE TABLE IF NOT EXISTS site_migrations(name TEXT PRIMARY KEY)");
    const applied = db.prepare("SELECT 1 FROM site_migrations WHERE name=?");
    const record = db.prepare("INSERT INTO site_migrations VALUES(?)");
    for (const name of readdirSync(migrations).filter((name) => /^\d+_[\w]+\.sql$/.test(name)).sort()) {
      if (applied.get(name)) continue;
      db.exec(readFileSync(new URL(name, migrations), "utf8"));
      record.run(name);
    }
    db.exec("COMMIT");
  } catch (error) {
    db.exec("ROLLBACK");
    db.close();
    throw error;
  }

  function prepare(sql) {
    const statement = db.prepare(sql);
    function bound(args) {
      return {
        bind: (...values) => bound(values),
        first: (column) => {
          const row = statement.get(...args);
          return column ? row?.[column] ?? null : row ?? null;
        },
        all: () => ({ results: statement.all(...args) }),
        run: () => {
          if (statement.columns().length) {
            const results = statement.all(...args);
            return { results, meta: { changes: db.prepare("SELECT changes() AS n").get().n } };
          }
          return { meta: statement.run(...args) };
        },
      };
    }
    return bound([]);
  }

  return {
    prepare,
    batch(statements) {
      db.exec("BEGIN IMMEDIATE");
      try {
        const result = statements.map((stmt) => stmt.run());
        db.exec("COMMIT");
        return result;
      } catch (error) {
        db.exec("ROLLBACK");
        throw error;
      }
    },
    close: () => db.close(),
  };
}

import { DatabaseSync } from "node:sqlite";
import { ReleaseArchive } from "./archive.mjs";
import { validDid } from "./identity.mjs";
const [path, scope, key] = process.argv.slice(2);
const [kind, publisher, listing, ...tail] = (scope || "").split("/");
if (
  !path ||
  kind !== "g" ||
  !validDid(publisher) ||
  !/^[a-z2-7]{13}$/.test(listing) ||
  tail.length ||
  !/^[0-9a-f]{32}$/.test(key || "")
)
  throw Error(
    "Supply the database path, production game scope and exact build key.",
  );
const db = new DatabaseSync(path);
try {
  const archive = new ReleaseArchive(db);
  if (!archive.get(scope, key))
    throw Error("The retained release was not found.");
  archive.remove(scope, key);
  console.log("Removed the retained release.");
} finally {
  db.close();
}

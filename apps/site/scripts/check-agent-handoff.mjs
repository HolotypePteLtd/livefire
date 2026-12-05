// Run with node --test scripts/check-agent-handoff.mjs (Node 24+).
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import test from "node:test";
import { handleHandoff } from "../lib/agent-handoff.mjs";

test("only the registering harness can collect its provider response", async () => {
  const sqlite = new DatabaseSync(":memory:");
  sqlite.exec(readFileSync(new URL("../migrations/0004_agent_handoffs.sql", import.meta.url), "utf8"));
  const db = {
    prepare(sql) {
      return { bind(...args) {
        const statement = sqlite.prepare(sql);
        const run = () => {
          const results = statement.all(...args);
          return { results, meta: sqlite.prepare("SELECT changes() AS changes").get() };
        };
        return {run};
      }};
    },
    batch(queries) {return queries.map(q => q.run());},
  };
  const issuer = "https://pds.example", base = "https://livefire.example/api/agent-auth/";
  const call = (path, method, headers={}, body) => handleHandoff(new Request(base+path, {method,headers,body}),path.split("?")[0],db);
  const state = "abcdefghijk1234567890AB";
  const register = async (state) => {
    const body=JSON.stringify({state,issuer});
    return call("start","POST",{"Content-Length":String(body.length)},body);
  };
  const reg=await register(state);
  assert.equal(reg.status,201);
  const {pollToken}=await reg.json();
  assert.equal((await register(state)).status,409);
  const poll=(secret)=>call("poll","POST",{Authorization:"Bearer "+secret});
  assert.equal((await poll("a".repeat(64))).status,410);
  assert.equal((await poll(pollToken)).status,202);
  const callback=(st,params)=>call("callback?"+new URLSearchParams({state:st,...params}),"GET");
  assert.equal((await callback(state,{iss:"https://other.example",code:"invalid"})).status,400);
  const done=await callback(state,{iss:issuer,code:"fixture"});
  assert.equal(done.status,200);
  assert.equal(done.headers.get("Referrer-Policy"),"no-referrer");
  assert.equal((await callback(state,{iss:issuer,code:"replaced"})).status,400);
  assert.deepEqual(await (await poll(pollToken)).json(),{state,iss:issuer,code:"fixture"});
  assert.equal((await poll(pollToken)).status,410);
  const deny=await (await register(state)).json();
  assert.equal((await callback(state,{error:"access_denied"})).status,200);
  assert.deepEqual(await (await poll(deny.pollToken)).json(),{state,error:"access_denied"});
  const old=await (await register(state)).json();
  sqlite.exec("UPDATE agent_handoffs SET expires=0");
  assert.equal((await callback(state,{iss:issuer,code:"late"})).status,400);
  assert.equal((await poll(old.pollToken)).status,410);
  sqlite.close();
});

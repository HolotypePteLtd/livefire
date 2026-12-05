// Login proofs map to a private Livefire account. Only the PDS grants repo access.
import {
  fetchWithoutRedirects,
  publicBytes,
  validDid,
} from "../../game_gateway/identity.mjs";
const encoder = new TextEncoder();
const b64 = (bytes) =>
  btoa(String.fromCharCode(...new Uint8Array(bytes)))
    .replaceAll("+", "-")
    .replaceAll("/", "_")
    .replace(/=+$/, "");
const from64 = (s) =>
  Uint8Array.from(atob(s.replaceAll("-", "+").replaceAll("_", "/")), (c) =>
    c.charCodeAt(0),
  );
const random = (n = 32) => b64(crypto.getRandomValues(new Uint8Array(n)));
const hash = async (s) =>
  b64(await crypto.subtle.digest("SHA-256", encoder.encode(s)));
const now = () => Math.floor(Date.now() / 1000);

const flowCookie = "__Host-lf-flow",
  sessionCookie = "__Host-lf-publisher";
const cookie = (name, value, age) =>
  name +
  "=" +
  value +
  "; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=" +
  age;
const cookies = (req) =>
  Object.fromEntries(
    (req.headers.get("Cookie") || "").split(/;\s*/).map((v) => v.split("=")),
  );
const json = (data, status = 200) =>
  Response.json(data, {
    status,
    headers: { "Cache-Control": "no-store", "Referrer-Policy": "no-referrer" },
  });
const fail = (message, status = 400) => {
  throw Object.assign(new Error(message), { status });
};
const attach = (response, name, value, age) => {
  response.headers.append("Set-Cookie", cookie(name, value, age));
  return response;
};
const supported = (env) =>
  !env.PUBLISHER_KEY
    ? []
    : [
        ...(env.GOOGLE_CLIENT_ID && env.GOOGLE_CLIENT_SECRET ? ["google"] : []),
        ...(env.GITHUB_CLIENT_ID && env.GITHUB_CLIENT_SECRET ? ["github"] : []),
        ...(env.RESEND_API_KEY && env.PUBLISHER_EMAIL_FROM ? ["email"] : []),
      ];
const redirect = (url) =>
  new Response(null, {
    status: 303,
    headers: {
      Location: url,
      "Cache-Control": "no-store",
      "Referrer-Policy": "no-referrer",
    },
  });
async function upstream(url, init = {}) {
  const response = await fetchWithoutRedirects(url, {
    ...init,
    signal: AbortSignal.timeout(10000),
  });
  const body = JSON.parse(
    new TextDecoder().decode(await publicBytes(response, 65536)),
  );
  return { ok: response.ok, body };
}
async function keyFor(env) {
  return crypto.subtle.importKey(
    "raw",
    from64(env.PUBLISHER_KEY),
    "AES-GCM",
    false,
    ["encrypt", "decrypt"],
  );
}
async function managedRepo(env, account, requestedHandle) {
  const node = env.ASSET_NODE_ORIGIN;
  const pds = env.ASSET_PDS_ORIGIN;
  if (!node || !pds) fail("Publisher account hosting is unavailable.", 503);

  const db = env.PUBLISHERS;
  const read = () =>
    db
      .prepare(
        "SELECT did,handle,encrypted_key FROM publisher_accounts WHERE id=?",
      )
      .bind(account)
      .first();
  let row = await read();
  if (
    !row.did &&
    requestedHandle &&
    !/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(requestedHandle)
  )
    fail("Choose a lowercase handle with letters, numbers or hyphens.");
  if (!row.encrypted_key) {
    if (!requestedHandle) fail("Choose a publisher handle.");
    const pair = await crypto.subtle.generateKey(
      { name: "ECDSA", namedCurve: "P-256" },
      true,
      ["sign", "verify"],
    );
    const exported = await crypto.subtle.exportKey("jwk", pair.privateKey);
    const iv = crypto.getRandomValues(new Uint8Array(12));
    const sealed = await crypto.subtle.encrypt(
      { name: "AES-GCM", iv, additionalData: encoder.encode(account) },
      await keyFor(env),
      encoder.encode(JSON.stringify(exported)),
    );
    await db
      .prepare(
        "UPDATE publisher_accounts SET encrypted_key=?,handle=? WHERE id=? AND encrypted_key IS NULL",
      )
      .bind(
        b64(iv) + "." + b64(sealed),
        requestedHandle + "." + new URL(pds).hostname,
        account,
      )
      .run();
    row = await read();
  }
  const [iv, sealed] = row.encrypted_key.split(".").map(from64);
  const jwk = JSON.parse(
    new TextDecoder().decode(
      await crypto.subtle.decrypt(
        { name: "AES-GCM", iv, additionalData: encoder.encode(account) },
        await keyFor(env),
        sealed,
      ),
    ),
  );
  const key = await crypto.subtle.importKey(
    "jwk",
    jwk,
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["sign"],
  );
  async function proof(did, nonce) {
    const part = (value) => b64(encoder.encode(JSON.stringify(value)));
    const input =
      part({ alg: "ES256" }) +
      "." +
      part({ iss: did, sub: did, nonce, iat: now() });
    return (
      input +
      "." +
      b64(
        await crypto.subtle.sign(
          { name: "ECDSA", hash: "SHA-256" },
          key,
          encoder.encode(input),
        ),
      )
    );
  }
  const post = (path, data) =>
    upstream(node + path, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(data),
    });
  let reply;
  if (row.did) {
    const { body } = await upstream(
      node + "/ident/nonce?did=" + encodeURIComponent(row.did),
    );
    if (!body.nonce) fail("The hosted publisher could not be unlocked.", 503);
    reply = await post("/ident/recover", {
      did: row.did,
      nonce: body.nonce,
      assertion: await proof(row.did, body.nonce),
    });
  } else {
    const { kty, crv, x, y } = jwk;
    const data = {
      handle: requestedHandle
        ? requestedHandle + "." + new URL(pds).hostname
        : row.handle,
      rotationPubJwk: { kty, crv, x, y },
    };
    reply = await post("/ident/device-account", data);
    if (reply.body.error?.code === "recovery_required") {
      const { did, nonce } = reply.body;
      reply = await post("/ident/device-account", {
        ...data,
        nonce,
        assertion: await proof(did, nonce),
      });
    }
  }
  const result = reply.body;
  if (
    !reply.ok ||
    !result.accessJwt ||
    !/^did:plc:[a-z2-7]{24}$/.test(result.did) ||
    result.pdsUrl?.replace(/\/$/, "") !== pds ||
    (row.did && row.did !== result.did)
  )
    fail(
      "The PDS could not open this publisher. Check the handle or retry.",
      502,
    );
  await db
    .prepare(
      "UPDATE publisher_accounts SET did=?,handle=? WHERE id=? AND (did IS NULL OR did=?)",
    )
    .bind(result.did, result.handle, account, result.did)
    .run();
  return {
    did: result.did,
    handle: result.handle,
    pdsUrl: pds,
    accessJwt: result.accessJwt,
  };
}
const oauthProviders = {
  google: {
    authorize: "https://accounts.google.com/o/oauth2/v2/auth",
    token: "https://oauth2.googleapis.com/token",
    user: "https://openidconnect.googleapis.com/v1/userinfo",
    scope: "openid",
  },
  github: {
    authorize: "https://github.com/login/oauth/authorize",
    token: "https://github.com/login/oauth/access_token",
    user: "https://api.github.com/user",
    scope: "",
  },
};
async function auth(request, env, action) {
  const url = new URL(request.url),
    db = env.PUBLISHERS,
    jar = cookies(request),
    enabled = supported(env);
  if (!db) fail("Publisher service is unavailable.", 503);
  const token = jar[sessionCookie],
    tokenHash = token ? await hash(token) : "";
  const session = tokenHash
    ? await db
        .prepare(
          "SELECT s.account,a.did,a.handle,a.preferred_did FROM publisher_sessions s JOIN publisher_accounts a ON a.id=s.account WHERE s.token=? AND expires>?",
        )
        .bind(tokenHash, now())
        .first()
    : null;
  if (action === "session" && request.method === "GET")
    return json({
      providers: enabled,
      signedIn: !!session,
      hostedDid: session?.did,
      handle: session?.handle,
      preferredDid: session?.preferred_did,
    });
  const callback = action === "callback" && request.method === "GET";
  if (
    !callback &&
    (request.method !== "POST" ||
      request.headers.get("Origin") !== url.origin ||
      !request.headers.get("Content-Type")?.startsWith("application/json"))
  )
    fail("Invalid publisher request.", 403);
  const input = callback
    ? {}
    : JSON.parse(new TextDecoder().decode(await publicBytes(request, 2048)));
  if (action === "logout") {
    if (tokenHash)
      await db
        .prepare("DELETE FROM publisher_sessions WHERE token=?")
        .bind(tokenHash)
        .run();
    return attach(json({ ok: true }), sessionCookie, "", 0);
  }
  if (action === "preference") {
    if (!session) fail("Sign in again.", 401);
    if (input.did !== null && !validDid(input.did)) fail("Invalid publisher.");
    // A preference is a display hint only. It can never authorize repository access.
    await db
      .prepare("UPDATE publisher_accounts SET preferred_did=? WHERE id=?")
      .bind(input.did, session.account)
      .run();
    return json({ ok: true });
  }
  if (action === "repository") {
    if (!session) fail("Sign in again.", 401);
    return json(await managedRepo(env, session.account, input.handle));
  }
  const provider =
    action === "email" || action === "verify" ? "email" : input.provider;
  const callbackUrl = url.origin + "/api/publisher/callback";
  if (action === "start" || action === "email") {
    if (
      !enabled.includes(provider) ||
      (action === "start" && !oauthProviders[provider])
    )
      fail("This sign-in method is unavailable.", 404);
    if (input.link && !session)
      fail("Sign in before linking another login.", 401);
    const id = random(),
      verifier = random(),
      expires = now() + 600;
    await db.batch([
      db
        .prepare("DELETE FROM publisher_challenges WHERE expires<?")
        .bind(now()),
      db.prepare("DELETE FROM publisher_sessions WHERE expires<?").bind(now()),
    ]);
    let subject = null,
      stored = verifier,
      response;
    if (provider === "email") {
      subject = String(input.email || "")
        .trim()
        .toLowerCase();
      if (subject.length > 254 || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(subject))
        fail("Enter a valid email address.");
      const code = String(
        crypto.getRandomValues(new Uint32Array(1))[0] % 100000000,
      ).padStart(8, "0");
      stored = await hash(id + ":" + code);
      // Atomic per-address and per-source limits also cover simultaneous sends.
      const ip = await hash(request.headers.get("CF-Connecting-IP") || "local");
      const inserted = await db
        .prepare(
          "INSERT INTO publisher_challenges(id,provider,subject,verifier,expires,account,source) SELECT ?,?,?,?,?,?,? WHERE NOT EXISTS(SELECT 1 FROM publisher_challenges WHERE provider='email' AND subject=? AND expires>?) AND (SELECT count(*) FROM publisher_challenges WHERE source=? AND expires>?)<8",
        )
        .bind(
          await hash(id),
          provider,
          subject,
          stored,
          expires,
          input.link ? session.account : null,
          ip,
          subject,
          expires - 60,
          ip,
          now(),
        )
        .run();
      if (!inserted.meta.changes)
        fail("Wait a minute before requesting another code.", 429);
      const sent = await upstream("https://api.resend.com/emails", {
        method: "POST",
        headers: {
          Authorization: "Bearer " + env.RESEND_API_KEY,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          from: env.PUBLISHER_EMAIL_FROM,
          to: subject,
          subject: "Your Livefire sign-in code",
          text:
            "Your Livefire code is " + code + ". It expires in ten minutes.",
        }),
      });
      if (!sent.ok) fail("The email could not be sent.", 502);
      response = json({ ok: true });
    } else {
      await db
        .prepare(
          "INSERT INTO publisher_challenges(id,provider,verifier,expires,account,idea) VALUES(?,?,?,?,?,?)",
        )
        .bind(
          await hash(id),
          provider,
          verifier,
          expires,
          input.link ? session.account : null,
          input.idea ? 1 : 0,
        )
        .run();
      const dest = new URL(oauthProviders[provider].authorize);
      dest.search = new URLSearchParams({
        client_id: env[provider.toUpperCase() + "_CLIENT_ID"],
        redirect_uri: callbackUrl,
        response_type: "code",
        scope: oauthProviders[provider].scope,
        state: id,
        code_challenge_method: "S256",
        code_challenge: await hash(verifier),
      });
      response = json({ url: dest.href });
    }
    return attach(response, flowCookie, id, 600);
  }
  if (!callback && action !== "verify") fail("Unknown sign-in method.", 404);
  const id = jar[flowCookie];
  if (!id || (callback && id !== url.searchParams.get("state")))
    fail("This sign-in request expired.");
  const challengeKey = await hash(id);
  let flow;
  if (callback)
    flow = await db
      .prepare(
        "DELETE FROM publisher_challenges WHERE id=? AND provider!='email' AND expires>? RETURNING *",
      )
      .bind(challengeKey, now())
      .first();
  else {
    const check = await hash(id + ":" + String(input.code));
    flow = await db
      .prepare(
        "DELETE FROM publisher_challenges WHERE id=? AND provider='email' AND verifier=? AND subject=? AND attempts<5 AND expires>? RETURNING *",
      )
      .bind(
        challengeKey,
        check,
        String(input.email).trim().toLowerCase(),
        now(),
      )
      .first();
    if (!flow)
      await db
        .prepare(
          "UPDATE publisher_challenges SET attempts=attempts+1 WHERE id=? AND attempts<5",
        )
        .bind(challengeKey)
        .run();
  }
  if (
    !flow ||
    !enabled.includes(flow.provider) ||
    (flow.account && session?.account !== flow.account)
  )
    fail("The sign-in request or code is invalid or expired.", 401);
  let subject = flow.subject;
  if (callback) {
    const p = oauthProviders[flow.provider],
      prefix = flow.provider.toUpperCase();
    if (!url.searchParams.get("code")) fail("Sign-in was canceled.");
    const tokenResult = await upstream(p.token, {
      method: "POST",
      headers: { Accept: "application/json" },
      body: new URLSearchParams({
        grant_type: "authorization_code",
        client_id: env[prefix + "_CLIENT_ID"],
        client_secret: env[prefix + "_CLIENT_SECRET"],
        code: url.searchParams.get("code"),
        redirect_uri: callbackUrl,
        code_verifier: flow.verifier,
      }),
    });
    if (!tokenResult.ok || !tokenResult.body.access_token)
      fail("The sign-in provider refused this request.", 401);
    const profile = await upstream(p.user, {
      headers: {
        Authorization: "Bearer " + tokenResult.body.access_token,
        "User-Agent": "Livefire Publisher",
        Accept: "application/json",
      },
    });
    const raw = flow.provider === "google" ? profile.body.sub : profile.body.id;
    if (!profile.ok || !raw)
      fail("The sign-in provider could not verify this account.", 401);
    subject = String(raw);
  }
  const key = flow.account || crypto.randomUUID();
  await db.batch([
    db
      .prepare("INSERT OR IGNORE INTO publisher_accounts(id) VALUES(?)")
      .bind(key),
    db
      .prepare(
        "INSERT OR IGNORE INTO publisher_logins(provider,subject,account) VALUES(?,?,?)",
      )
      .bind(flow.provider, subject, key),
  ]);
  const login = await db
    .prepare(
      "SELECT account FROM publisher_logins WHERE provider=? AND subject=?",
    )
    .bind(flow.provider, subject)
    .first();
  if (login.account !== key && !flow.account)
    await db
      .prepare(
        "DELETE FROM publisher_accounts WHERE id=? AND NOT EXISTS(SELECT 1 FROM publisher_logins WHERE account=?)",
      )
      .bind(key, key)
      .run();
  if (flow.account && login.account !== flow.account)
    fail("That sign-in already belongs to another publisher.", 409);
  const fresh = random(),
    age = 30 * 86400;
  await db
    .prepare(
      "INSERT INTO publisher_sessions(token,account,expires) VALUES(?,?,?)",
    )
    .bind(await hash(fresh), login.account, now() + age)
    .run();
  if (tokenHash)
    await db
      .prepare("DELETE FROM publisher_sessions WHERE token=?")
      .bind(tokenHash)
      .run();
  return attach(
    attach(
      callback
        ? redirect("/publish/" + (flow.idea ? "?start=idea" : ""))
        : json({ ok: true }),
      sessionCookie,
      fresh,
      age,
    ),
    flowCookie,
    "",
    0,
  );
}
export async function handleAuth(request, env, action) {
  try {
    return await auth(request, env, action);
  } catch (error) {
    if (action === "callback") return redirect("/publish/?login_error=1");
    return json(
      {
        error: error.status
          ? error.message
          : "Publisher service temporarily unavailable.",
      },
      error.status || 503,
    );
  }
}

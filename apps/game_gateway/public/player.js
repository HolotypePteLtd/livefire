// This bootstrap runs inside an opaque game frame. Only the outer, platform-
// authored document touches browser storage. No PDS token crosses this boundary.
function startGame(options) {
  for (const area of ["localStorage", "sessionStorage"]) {
    const values = new Map(options[area]);
    const notify = (op, key, value) =>
      parent.postMessage(
        { type: "game-storage", area, op, key, value },
        options.origin,
      );
    const storage = {
      get length() {
        return values.size;
      },
      key(i) {
        return [...values.keys()][i] ?? null;
      },
      getItem(key) {
        return values.get(String(key)) ?? null;
      },
      setItem(key, value) {
        key = String(key);
        value = String(value);
        if (
          key.length > 512 ||
          value.length > 32768 ||
          (!values.has(key) && values.size >= 128) ||
          [...values].reduce(
            (size, [k, v]) => size + (k === key ? 0 : k.length + v.length),
            key.length + value.length,
          ) > 65536
        )
          throw new DOMException("Game storage is full.", "QuotaExceededError");
        values.set(key, value);
        notify("set", key, value);
      },
      removeItem(key) {
        key = String(key);
        values.delete(key);
        notify("remove", key);
      },
      clear() {
        values.clear();
        notify("clear");
      },
    };
    Object.defineProperty(window, area, { value: storage });
  }
  // Relative page links stay inside the same game's storage and room scope.
  document.addEventListener("click", (event) => {
    const link = event.target.closest?.("a[href]");
    if (
      !link ||
      event.defaultPrevented ||
      event.button !== 0 ||
      link.hasAttribute("download") ||
      link.getAttribute("href").startsWith("#") ||
      (link.target && link.target !== "_self")
    )
      return;
    const dest = new URL(link.href);
    if (
      dest.href.startsWith(options.assets) &&
      /\.html?$/i.test(dest.pathname)
    ) {
      event.preventDefault();
      parent.postMessage(
        { type: "game-navigate", url: dest.href },
        options.origin,
      );
    }
  });
  addEventListener("message", (event) => {
    if (
      event.source === parent &&
      event.origin === options.origin &&
      event.data?.type === "game-hash"
    )
      dispatchEvent(
        new CustomEvent("livefire-hash", { detail: event.data.hash }),
      );
  });
  function workerCall(route, params) {
    return new Promise((resolve, reject) => {
      const port = new MessageChannel();
      const timer = setTimeout(() => {
        port.port1.close();
        reject(
          Error("Worker response timed out. Retry with the same request ID."),
        );
      }, 45000);
      port.port1.onmessage = ({ data }) => {
        clearTimeout(timer);
        port.port1.close();
        if (data.error)
          reject(
            Object.assign(Error(data.error), {
              status: data.status,
              requestId: params.requestId,
            }),
          );
        else resolve(data.result);
      };
      parent.postMessage(
        { type: "game-invoke", route, ...params },
        options.origin,
        [port.port2],
      );
    });
  }
  function joinWorkerRoom(room, { onSnapshot, onClose } = {}) {
    return new Promise((resolve, reject) => {
      const channel = new MessageChannel();
      const port = channel.port1;
      let pending, connected = false, closed = false;
      const finish = (error) => {
        if (closed) return;
        closed = true;
        clearTimeout(timeout);
        port.postMessage({ type: "close" });
        port.close();
        if (pending) pending.reject(error || Error("Room connection closed."));
        if (connected) onClose?.(error);
        else reject(error || Error("Room connection closed."));
      };
      const timeout = setTimeout(() => finish(Error("Room join timed out.")), 30000);
      port.onmessage = ({ data }) => {
        switch (data.type) {
          case "ready":
            connected = true;
            clearTimeout(timeout);
            resolve(Object.freeze({
              player: data.player,
              send(input) {
                if (closed || pending)
                  return Promise.reject(Error("Room closed or an input is pending."));
                return new Promise((resolve, reject) => {
                  pending = { resolve, reject };
                  try {
                    port.postMessage({ type: "input", input });
                  } catch (error) {
                    pending = null;
                    reject(error);
                  }
                });
              },
              close: () => finish(),
            }));
            break;
          case "snapshot":
            port.postMessage({ type: "snapshot-received" });
            onSnapshot?.(data.snapshot);
            break;
          case "ack": {
            const reply = pending;
            pending = null;
            if (data.error)
              reply?.reject(Object.assign(Error(data.error), { status: data.status }));
            else reply?.resolve();
            break;
          }
          case "closed":
            finish(data.error && Object.assign(Error(data.error), { status: data.status }));
            break;
        }
      };
      parent.postMessage({ type: "game-worker-room", room }, options.origin, [channel.port2]);
    });
  }
  window.livefire = Object.freeze({
    url: options.url,
    matchUrl: options.matchUrl || options.url,
    scope: options.scope,
    release: options.worker || null,
    ...(options.roomWorker ? { joinWorkerRoom } : {}),
    ...(options.identityOrigin && options.worker ? {
      guestIdentityOrigin: options.identityOrigin,
      connectGuest: (session) => workerCall("guest", {session}),
    } : {}),
    ...(options.worker
      ? {
          invoke: (
            operation,
            input,
            { requestId = crypto.randomUUID() } = {},
          ) => workerCall("invoke", { operation, input, requestId }),
          createMatch: (action) => workerCall("create", { action }),
          submitAction: (action) => workerCall("transition", { action }),
          readMatch: (match) => workerCall("match", { match }),
          startJob: (
            operation,
            input,
            { requestId = crypto.randomUUID() } = {},
          ) => workerCall("jobs", { operation, input, requestId }),
          resumeJob: (jobId, step) => workerCall("resume", { jobId, step }),
          jobStatus: (jobId) => workerCall("status", { jobId }),
          cancelJob: (jobId) => workerCall("cancel", { jobId }),
        }
      : {}),
    ...(options.agent ? { agentInstructions: options.agent } : {}),
    setHash(hash) {
      if (typeof hash !== "string" || hash.length > 4096) return;
      parent.postMessage({ type: "game-hash", hash }, options.origin);
    },
    newRoom() {
      return Array.from(crypto.getRandomValues(new Uint8Array(32)), (b) =>
        b.toString(16).padStart(2, "0"),
      ).join("");
    },
    async readRoom(id) {
      return room(id);
    },
    async writeRoom(id, version, state) {
      return room(id, {
        method: "PUT",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ version, state }),
      });
    },
  });
  async function room(id, init) {
    if (!/^[0-9a-f]{64}$/.test(id)) throw Error("Invalid room invitation.");
    const response = await fetch(options.room + id, {
      ...init,
      credentials: "omit",
      referrerPolicy: "no-referrer",
    });
    const value = await response.json();
    if (!response.ok)
      throw Object.assign(
        Error(value.error || "Room changed. Read it again."),
        { status: response.status, current: value },
      );
    return value;
  }
}

async function play(bootstrap) {
  const frame = document.querySelector("iframe"),
    info = document.querySelector("main").dataset;
  if (info.agent) {
    const panel = document.querySelector("details"),
      field = panel.querySelector("textarea");
    field.value =
      "Follow the game developer’s instructions at " +
      info.agent +
      " and ask me to approve publication in my browser.";
    panel.querySelector("button").onclick = async () => {
      const status = panel.querySelector("output");
      try {
        await navigator.clipboard.writeText(field.value);
        status.textContent = "Copied.";
      } catch {
        field.focus();
        field.select();
        status.textContent =
          "Instructions selected. Use your device’s Copy command.";
      }
    };
  }
  async function workerRequest(route, body = {}) {
    const result = await fetch(new URL("worker/" + route, location.href), {
      method: "POST",
      credentials: "same-origin",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ ...body, release: info.worker }),
      signal: AbortSignal.timeout(40000),
    });
    const data = await result.json();
    if (!result.ok)
      throw Object.assign(Error(data.error || "Worker unavailable."), {
        status: result.status,
      });
    return data;
  }
  let roomConnection = null;
  const stopRoom = () => roomConnection?.abort();
  addEventListener("pagehide", stopRoom);
  async function roomTransport(action, ticket, signal, input) {
    const reply = await fetch("/api/room-worker/" + action, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ ticket, input }),
      signal,
    });
    if (!reply.ok) {
      const data = await reply.json();
      throw Object.assign(Error(data.error || "Room worker unavailable."), { status: reply.status });
    }
    return reply;
  }
  async function openWorkerRoom(room, port) {
    if (roomConnection) {
      port.postMessage({ type: "closed", error: "Close your current room before joining another.", status: 409 });
      port.close();
      return;
    }
    const connection = new AbortController();
    roomConnection = connection;
    const signal = connection.signal;
    let ticket, reading = false, pending = false, awaitingSnapshot = false, latest;
    const deliverSnapshot = () => {
      if (!awaitingSnapshot && latest) {
        awaitingSnapshot = true;
        port.postMessage({ type: "snapshot", snapshot: latest });
        latest = null;
      }
    };
    port.onmessage = async ({ data }) => {
      if (data?.type === "close") connection.abort();
      if (data?.type === "snapshot-received") {
        awaitingSnapshot = false;
        deliverSnapshot();
      }
      if (data?.type !== "input" || !reading || pending || signal.aborted) return;
      pending = true;
      try {
        const input = JSON.stringify(data.input);
        if (!input || new TextEncoder().encode(input).length > 7000)
          throw Object.assign(Error("Room inputs must be JSON and at most 7000 bytes."), { status: 413 });
        const response = await roomTransport("input", ticket, signal, JSON.parse(input));
        await response.json();
        port.postMessage({ type: "ack" });
      } catch (error) {
        port.postMessage({ type: "ack", error: error.message, status: error.status || 503 });
      } finally {
        pending = false;
      }
    };
    try {
      const { result } = await workerRequest("room-join", { room });
      ticket = result.ticket;
      const response = await roomTransport("stream", ticket, signal);
      const reader = response.body.pipeThrough(new TextDecoderStream()).getReader();
      reading = true;
      port.postMessage({ type: "ready", player: result.player });
      let text = "";
      try {
        while (!signal.aborted) {
          const { value, done } = await reader.read();
          if (done) break;
          text += value;
          let newline;
          while ((newline = text.indexOf("\n")) >= 0) {
            const line = text.slice(0, newline);
            text = text.slice(newline + 1);
            if (line) {
              latest = JSON.parse(line);
              deliverSnapshot();
            }
          }
          if (text.length > 65536) throw Error("Room snapshot exceeds the size limit.");
        }
      } finally {
        await reader.cancel().catch(() => {});
      }
      port.postMessage({ type: "closed" });
    } catch (error) {
      port.postMessage({ type: "closed", error: signal.aborted ? undefined : error.message, status: error.status || 503 });
    } finally {
      if (ticket) {
        await roomTransport("leave", ticket, AbortSignal.timeout(3000))
          .then((response) => response.body?.cancel())
          .catch(() => {});
      }
      roomConnection = null;
      port.close();
    }
  }
  if (info.worker) {
    const panel = document.getElementById("worker-account");
    panel.addEventListener("guest-connected", (event) => account(event.detail));
    const form = panel.querySelector("form"),
      status = panel.querySelector("output");
    const logout = panel.querySelector("[data-logout]"),
      bindings = panel.querySelector("[data-bindings]");
    const scopeDid = location.pathname.split("/")[2];
    const guest = panel.querySelector("[data-guest]");
    if (guest)
      guest.onclick = async () => {
        guest.disabled = true;
        try {
          // Only the trusted outer origin can access the device key.
          const storageKey = "livefire.worker.identity";
          let jwk;
          if (localStorage.getItem(storageKey))
            jwk = JSON.parse(localStorage.getItem(storageKey));
          else {
            const pair = await crypto.subtle.generateKey(
              { name: "ECDSA", namedCurve: "P-256" },
              true,
              ["sign", "verify"],
            );
            jwk = await crypto.subtle.exportKey("jwk", pair.privateKey);
            localStorage.setItem(storageKey, JSON.stringify(jwk));
          }
          const { kty, crv, x, y } = jwk,
            publicKey = { kty, crv, x, y };
          let response = await workerRequest("device", { publicKey });
          if (response.challenge) {
            const { did, nonce } = response.challenge;
            const key = await crypto.subtle.importKey(
              "jwk",
              jwk,
              { name: "ECDSA", namedCurve: "P-256" },
              false,
              ["sign"],
            );
            const base64 = (bytes) =>
              btoa(String.fromCharCode(...bytes))
                .replaceAll("+", "-")
                .replaceAll("/", "_")
                .replace(/=+$/, "");
            const part = (obj) =>
              base64(new TextEncoder().encode(JSON.stringify(obj)));
            const message =
              part({ alg: "ES256" }) +
              "." +
              part({
                iss: did,
                sub: did,
                nonce,
                iat: Math.floor(Date.now() / 1000),
              });
            const sig = await crypto.subtle.sign(
              { name: "ECDSA", hash: "SHA-256" },
              key,
              new TextEncoder().encode(message),
            );
            response = await workerRequest("device", {
              publicKey,
              nonce,
              assertion: message + "." + base64(new Uint8Array(sig)),
            });
          }
          account(response.did);
        } catch (err) {
          status.textContent = err.message;
        } finally {
          guest.disabled = false;
        }
      };
    function account(did) {
      if (guest) guest.hidden = !!did;
      form.hidden = !!did;
      logout.hidden = !did;
      bindings.hidden =
        !did || (did !== scopeDid && did !== "did:plc:" + scopeDid);
      status.textContent = did ? "Signed in as " + did : "Signed out.";
    }
    workerRequest("session")
      .then((data) => account(data.did))
      .catch((err) => (status.textContent = err.message));
    form.onsubmit = async (event) => {
      event.preventDefault();
      const popup = window.open("about:blank", "_blank");
      if (!popup) {
        status.textContent = "Allow a sign-in tab and try again.";
        return;
      }
      popup.opener = null;
      form.querySelector("button").disabled = true;
      try {
        const { authorizationUrl } = await workerRequest("login", {
          handle: form.elements.handle.value.trim(),
        });
        popup.location.replace(authorizationUrl);
        status.textContent = "Complete sign-in in the other tab.";
        for (let i = 0; i < 180; i++) {
          await new Promise((resolve) => setTimeout(resolve, 2000));
          const result = await workerRequest("poll");
          if (result.did) {
            account(result.did);
            return;
          }
        }
        throw Error("Sign-in expired. Try again.");
      } catch (err) {
        status.textContent = err.message;
      } finally {
        form.querySelector("button").disabled = false;
      }
    };
    logout.onclick = () =>
      workerRequest("logout")
        .then(() => {
          stopRoom();
          return account(null);
        })
        .catch((err) => (status.textContent = err.message));
    const environment = bindings.querySelector("[data-environment]");
    const production = () => environment?.value === "production";
    const retainButton = bindings.querySelector("[data-retain]");
    if (retainButton)
      retainButton.onclick = async () => {
        try {
          const { result } = await workerRequest("retain");
          status.textContent = "Retained release: " + result.url;
        } catch (err) {
          status.textContent = err.message;
        }
      };
    const revoke = bindings.querySelector("[data-revoke-writes]");
    if (revoke)
      revoke.onclick = async () => {
        try {
          await workerRequest("authority", {
            production: production(),
            revoke: true,
          });
          status.textContent = "Public collection grants revoked.";
        } catch (err) {
          status.textContent = err.message;
        }
      };
    const refereeButton = bindings.querySelector("[data-referee]");
    if (refereeButton)
      refereeButton.onclick = async () => {
        try {
          const { result } = await workerRequest("authority", {
            production: production(),
          });
          status.textContent = "Public match referee: " + result.did;
        } catch (err) {
          status.textContent = err.message;
        }
      };
    const refreshBindings = async () => {
      if (!bindings.open || bindings.hidden) return;
      try {
        const config = await workerRequest("profiles", {
          production: production(),
        });
        for (const field of ["profiles", "bindings"]) {
          panel
            .querySelector("#worker-" + field)
            .replaceChildren(
              ...config[field].map((value) => new Option(value)),
            );
        }
        status.textContent = config.missing?.length
          ? "Set up these provider credentials: " +
            config.missing.join(", ") +
            ". Usage is billed to the account that owns each key."
          : "All declared provider credentials are configured.";
        if (config.bindings.length && !config.profiles.length)
          status.textContent = "This host has no provider profiles configured.";
      } catch (err) {
        status.textContent = err.message;
      }
    };
    bindings.addEventListener("toggle", refreshBindings);
    if (environment) environment.onchange = refreshBindings;
    bindings.querySelector("form").onsubmit = async (event) => {
      event.preventDefault();
      const fields = event.target.elements;
      try {
        await workerRequest("binding", {
          production: production(),
          allApproved: fields.allApproved.checked,
          binding: fields.binding.value,
          profile: fields.profile.value,
          secret: fields.secret.value,
        });
        status.textContent = fields.secret.value
          ? "Credential saved for this release."
          : "Binding removed.";
      } catch (err) {
        status.textContent = err.message;
      } finally {
        fields.secret.value = "";
      }
    };
  }
  const areaNames = ["localStorage", "sessionStorage"];
  const ns = "livefire.game:" + location.pathname.replace(/\/at\/[a-f0-9]{32}\/$/, "/");
  const read = (area) => {
    try {
      return new Map(JSON.parse(window[area].getItem(ns) || "[]"));
    } catch {
      return new Map();
    }
  };
  addEventListener("message", (e) => {
    if (e.source !== frame.contentWindow || e.origin !== "null") return;
    const msg = e.data;
    if (msg?.type === "game-worker-room" && info.roomWorker && e.ports[0]) {
      void openWorkerRoom(msg.room, e.ports[0]);
      return;
    }
    if (msg?.type === "game-invoke" && info.worker && e.ports[0]) {
      const reply = e.ports[0];
      const route = msg.route ?? "invoke";
      if (
        ![
          "invoke",
          "jobs",
          "status",
          "cancel",
          "resume",
          "create",
          "transition",
          ...(info.identityOrigin ? ["guest"] : []),
          "match",
        ].includes(route)
      ) {
        reply.close();
        return;
      }
      workerRequest(route, {
        session: route === "guest" ? msg.session : undefined,
        jobId: msg.jobId,
        step: msg.step,
        match: msg.match,
        action: msg.action,
        operation: msg.operation,
        input: msg.input,
        requestId: msg.requestId,
      })
        .then((data) => {
          if (route === "guest") {
            document.getElementById("worker-account").dispatchEvent(
              new CustomEvent("guest-connected", {detail: data.did}),
            );
            reply.postMessage({result: {did: data.did}});
          } else reply.postMessage(data);
        })
        .catch((err) =>
          reply.postMessage({ error: err.message, status: err.status || 503 }),
        )
        .finally(() => reply.close());
      return;
    }
    if (
      msg?.type === "game-hash" &&
      typeof msg.hash === "string" &&
      msg.hash.length <= 4096
    ) {
      const next = new URL(location.href);
      next.hash = msg.hash;
      if (next.href !== location.href) history.pushState(null, "", next);
      return;
    }
    if (
      msg?.type === "game-navigate" &&
      typeof msg.url === "string" &&
      msg.url.startsWith(info.assets)
    ) {
      const target = new URL(msg.url);
      const next = new URL(location.pathname, location.origin);
      const path = decodeURIComponent(
        target.pathname.slice(new URL(info.assets).pathname.length),
      );
      if (!/\.html?$/i.test(path)) return;
      next.search = target.search;
      next.searchParams.set("page", path);
      next.hash = target.hash;
      location.assign(next);
      return;
    }
    if (msg?.type !== "game-storage" || !areaNames.includes(msg.area)) return;
    const values = read(msg.area);
    if (msg.op === "clear") values.clear();
    else if (typeof msg.key !== "string" || msg.key.length > 512) return;
    else if (msg.op === "remove") values.delete(msg.key);
    else if (
      msg.op === "set" &&
      typeof msg.value === "string" &&
      msg.value.length <= 32768
    )
      values.set(msg.key, msg.value);
    else return;
    if (
      values.size > 128 ||
      [...values].reduce((n, [k, v]) => n + k.length + v.length, 0) > 65536
    )
      return;
    try {
      window[msg.area].setItem(ns, JSON.stringify([...values]));
    } catch {}
  });
  addEventListener("popstate", () => {
    frame.contentWindow?.postMessage(
      { type: "game-hash", hash: location.hash },
      "*",
    );
  });
  try {
    const result = await fetch(info.entry, { credentials: "omit" });
    if (!result.ok) throw Error("The entry page could not be loaded.");
    // Parse into an inert template. The browser will parse the serialized HTML
    // again in the sandbox, where scripts execute with the injected base URL.
    const template = document.createElement("template");
    const html = await result.text();
    const options = {
      origin: location.origin,
      url: location.href,
      matchUrl: info.matchUrl || null,
      assets: info.assets,
      agent: info.agent || null,
      scope: info.scope,
      worker: info.worker || null,
      roomWorker: !!info.roomWorker,
      identityOrigin: info.identityOrigin || null,
      room: new URL("room/", location.href).href,
    };
    for (const area of areaNames) options[area] = [...read(area)];
    const base = document.createElement("base");
    base.href = info.entry;
    const script = document.createElement("script");
    script.textContent =
      "(" +
      bootstrap.toString() +
      ")(" +
      JSON.stringify(options).replaceAll("<", "\\u003c") +
      ")";
    template.content.append(base, script);
    const prefix = template.innerHTML;
    // The first base and script must precede all game content, including
    // malformed markup. Preserve standards mode and let the HTML parser merge
    // the game's explicit head and body with the implicit ones.
    frame.srcdoc = "<!doctype html>" + prefix + html;
  } catch (err) {
    document.querySelector("main > output").textContent = err.message;
  }
}
play(startGame);

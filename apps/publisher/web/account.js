"use strict";

function initPublisherAccount() {
  const byId = (id) => document.getElementById(id);
  let current, repository, managedSession;
  let linking = false,
    leaving = false;
  const api = async (action, data) => {
    const response = await fetch("/api/publisher/" + action, {
      method: data ? "POST" : "GET",
      credentials: "same-origin",
      cache: "no-store",
      headers: data ? { "Content-Type": "application/json" } : {},
      body: data ? JSON.stringify(data) : undefined,
    });
    const result = await response.json();
    if (!response.ok)
      throw Error(result.error || "Publisher sign-in is unavailable.");
    return result;
  };
  const status = (error) => {
    byId(
      current && byId("accountGate").hidden ? "choiceStatus" : "loginStatus",
    ).textContent = error.message || String(error);
  };
  const oauth = () => import("./oauth.mjs");
  async function connect(event, field) {
    event.preventDefault();
    const button = event.currentTarget.querySelector("button");
    button.disabled = true;
    try {
      status("Opening your account provider…");
      await (
        await oauth()
      ).connect(
        byId(field).value,
        new URL(location.href).searchParams.get("start") === "idea",
      );
    } catch (error) {
      status(error);
      button.disabled = false;
    }
  }
  byId("atLogin").onsubmit = (event) => connect(event, "atHandle");
  byId("publisherChoice").onsubmit = (event) =>
    connect(event, "publisherHandle");
  byId("changePublisher").onclick = () => {
    byId("publisherChoice").hidden = !byId("publisherChoice").hidden;
    if (!byId("publisherChoice").hidden) byId("publisherHandle").focus();
  };
  byId("useHosted").onclick = async () => {
    try {
      await api("preference", { did: null });
      await repository?.signOut?.();
      location.reload();
    } catch (error) {
      status(error);
    }
  };
  byId("accountOut").onclick = async () => {
    if (leaving) return;
    leaving = true;
    try {
      if (managedSession) await api("logout", {});
      await repository?.signOut?.();
      window.hub.signOut();
      current = null;
      location.reload();
    } catch (error) {
      leaving = false;
      byId("publisherChoice").hidden = false;
      status(error);
    }
  };
  async function useRepository(repo) {
    byId("useHosted").hidden = !managedSession || !repo.who.external;
    const did = repo.who.did,
      origin = new URL(repo.who.pdsUrl).origin;
    window.hub.useRepository(did, origin, async (url, method, type, bytes) => {
      const endpoint = new URL(url);
      if (
        endpoint.origin !== origin ||
        !/^\/xrpc\/com\.atproto\.repo\.(?:getRecord|createRecord|putRecord|deleteRecord|uploadBlob)$/.test(
          endpoint.pathname,
        )
      )
        throw Error("Unexpected publishing endpoint.");
      const response = await repo.fetch(endpoint.pathname + endpoint.search, {
        method,
        redirect: "error",
        credentials: "omit",
        headers: type ? { "Content-Type": type } : {},
        body: method === "GET" ? undefined : bytes,
      });
      if (
        repo.who.external &&
        (response.status === 401 || response.status === 403)
      ) {
        byId("publisherChoice").hidden = false;
        byId("publisherHandle").value = did;
        byId("choiceStatus").textContent =
          "Reconnect this publisher to renew permission, then retry.";
      }
      return response;
    });
    repository = repo;
    if (repo.idea) history.replaceState(null, "", "?start=idea");
    await enterEditor(repo.who);
  }
  async function startHosted(handle) {
    const get = () => api("repository", handle ? { handle } : {});
    let credentials = await get();
    const who = {
      did: credentials.did,
      handle: credentials.handle,
      pdsUrl: credentials.pdsUrl,
      canWritePds: true,
    };
    await useRepository({
      who,
      async fetch(path, init) {
        const send = () =>
          fetch(new URL(path, who.pdsUrl), {
            ...init,
            headers: {
              ...init.headers,
              Authorization: "Bearer " + credentials.accessJwt,
            },
          });
        let response = await send();
        if (response.status === 401) {
          const renewed = await get();
          if (renewed.did !== who.did || renewed.pdsUrl !== who.pdsUrl)
            throw Error("Sign in again to this publisher.");
          credentials = renewed;
          response = await send();
        }
        return response;
      },
    });
  }
  async function startLogins() {
    let options;
    try {
      options = await api("session");
    } catch {
      options = { providers: [] };
    }
    managedSession = options.signedIn;
    byId("useHosted").hidden = true;
    const email = byId("emailForm");
    for (const provider of options.providers || []) {
      const button = document.createElement("button");
      button.className = "secondary";
      button.textContent =
        "Continue with " +
        { google: "Google", github: "GitHub", email: "email" }[provider];
      button.onclick = async () => {
        try {
          if (provider === "email") {
            email.hidden = false;
            byId("loginEmail").focus();
            return;
          }
          const { url } = await api("start", {
            provider,
            link: linking,
            idea: new URL(location.href).searchParams.get("start") === "idea",
          });
          location.assign(url);
        } catch (error) {
          status(error);
        }
      };
      byId("providerButtons").append(button);
    }
    email.onsubmit = async (event) => {
      event.preventDefault();
      const button = email.querySelector("button");
      button.disabled = true;
      try {
        const address = byId("loginEmail").value,
          code = byId("loginCode");
        if (code.disabled) {
          await api("email", { email: address, link: linking });
          byId("loginEmail").readOnly = true;
          code.disabled = code.closest("label").hidden = false;
          button.textContent = "Verify code";
          code.focus();
        } else {
          await api("verify", { email: address, code: code.value });
          location.reload();
        }
      } catch (error) {
        status(error);
      } finally {
        button.disabled = false;
      }
    };
    byId("linkLogin").hidden = !managedSession || !options.providers?.length;
    byId("linkLogin").onclick = () => {
      linking = true;
      byId("providerButtons").hidden = false;
      byId("publisherView").hidden = true;
      byId("accountGate").hidden = false;
      byId("hostedSetup").hidden = byId("resumeHosted").hidden = true;
      byId("atLogin").hidden = true;
      byId("accountTitle").textContent = "Add a sign-in method";
      status("Verify the new login to use it with this Livefire account.");
      const back = document.createElement("button");
      back.className = "text";
      back.textContent = "Back to publisher";
      back.onclick = () => location.reload();
      byId("providerButtons").append(back);
    };
    byId("hostedSetup").onsubmit = async (event) => {
      event.preventDefault();
      const button = event.currentTarget.querySelector("button");
      button.disabled = true;
      try {
        await api("preference", { did: null });
        await startHosted(byId("hostedHandle").value.trim());
      } catch (error) {
        status(error);
      } finally {
        button.disabled = false;
      }
    };
    byId("resumeHosted").onclick = async () => {
      try {
        await api("preference", { did: null });
        await startHosted();
      } catch (error) {
        status(error);
      }
    };
    const params = new URL(location.href).searchParams;
    if (params.has("login_error"))
      status("Sign-in was canceled or expired. Try again.");
    const callback =
      params.has("state") && (params.has("code") || params.has("error"));
    let external;
    try {
      external = await (await oauth()).resume();
    } catch (error) {
      status(error);
      if (callback) return;
    }
    if (
      external &&
      (!managedSession || callback || options.preferredDid === external.who.did)
    ) {
      if (managedSession && callback)
        await api("preference", { did: external.who.did });
      await useRepository(external);
    } else if (managedSession) {
      byId("providerButtons").hidden = true;
      if (options.preferredDid) {
        byId("atHandle").value = options.preferredDid;
        status(
          "Authorize your publishing account on this device, or use your Livefire publisher.",
        );
      }
      if (options.hostedDid && !options.preferredDid) await startHosted();
      else if (options.hostedDid) byId("resumeHosted").hidden = false;
      else byId("hostedSetup").hidden = false;
    }
  }
  async function enterEditor(who) {
    const { startPublisher } = await import("./editor.js");
    current = who;
    byId("accountStatus").textContent =
      "Publishing as " + (who.handle ? "@" + who.handle : who.did);
    byId("accountSummary").textContent = who.did;
    byId("accountGate").hidden = true;
    byId("publisherView").hidden = false;
    startPublisher({
      authorize,
      get current() {
        return current;
      },
    });
  }
  function authorize(owner) {
    if (current && owner && current.did !== owner)
      throw Error(
        "Sign out and sign in to the account that owns this listing.",
      );
    if (!current) throw Error("Sign in to your publisher account.");
    return current;
  }
  startLogins().catch(status);
}
if (window.hub) initPublisherAccount();
else
  document.addEventListener("hub-ready", initPublisherAccount, { once: true });

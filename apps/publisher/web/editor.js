"use strict";
const el = (id) => document.getElementById(id);
let prefix;
const textFields = ["name", "tagline", "url", "tags"];
let draft,
  busy = false,
  connected = false,
  reviewOwner,
  account,
  directoryReady = false,
  refresh = 0;
const empty = () => ({
  id: crypto.randomUUID(),
  step: "idea",
  pitch: "",
  multiplayer: false,
  name: "",
  tagline: "",
  url: "",
  tags: "",
  art: null,
  owner: account.current.did,
  key: null,
  cid: null,
});
const tags = () => [
  ...new Set(
    draft.tags
      .split(",")
      .map((t) => t.trim())
      .filter(Boolean),
  ),
];
const bytes = (s) => new TextEncoder().encode(s).length;
const note = (text) => {
  el("notice").textContent = text;
};
const call = async (method, body) =>
  JSON.parse(
    await window.hub[method](
      ...(body === undefined ? [] : [JSON.stringify(body)]),
    ),
  );
const pause = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function playUrl() {
  try {
    const u = new URL(draft.url);
    if (u.protocol === "https:" && !u.username && !u.password) return u;
  } catch {
    /* A partial URL is normal while typing. */
  }
  return null;
}
function savedDrafts() {
  return Object.keys(localStorage)
    .filter((k) => k.startsWith(prefix))
    .flatMap((k) => {
      try {
        const item = JSON.parse(localStorage.getItem(k));
        return item && (!item.owner || item.owner === account.current.did)
          ? [item]
          : [];
      } catch {
        return [];
      }
    });
}
function library() {
  const list = savedDrafts();
  if (!list.some((d) => d.id === draft.id)) list.push(draft);
  el("drafts").replaceChildren(
    ...list.map(
      (d) =>
        new Option(d.name || d.pitch?.slice(0, 45) || "Untitled draft", d.id),
    ),
  );
  el("drafts").value = draft.id;
}
function persist() {
  try {
    draft.owner ??= account.current.did;
    localStorage.setItem(prefix + draft.id, JSON.stringify(draft));
    el("saved").textContent = "Saved in this browser.";
    library();
    return true;
  } catch {
    el("saved").textContent =
      "Browser storage is full or disabled. Changes have not been saved.";
    return false;
  }
}
function display() {
  el("previewName").textContent = draft.name.trim() || "Your game";
  el("previewTagline").textContent = draft.tagline;
  el("domain").textContent = playUrl()?.hostname || "Play URL";
  el("initial").textContent =
    draft.name.trim().slice(0, 1).toUpperCase() || "◇";
  const img = el("image");
  const cover = draft.art || draft.artUrl;
  img.hidden = !cover;
  if (cover) img.src = cover;
  else img.removeAttribute("src");
  el("clearArt").hidden = !cover;
  el("chips").replaceChildren(
    ...tags()
      .slice(0, 8)
      .map((t) => {
        const chip = document.createElement("span");
        chip.textContent = t;
        return chip;
      }),
  );
}
function show(next) {
  ++refresh;
  connected = directoryReady = false;
  reviewOwner = null;
  for (const id of ["idea", "details", "review", "result"])
    el(id).hidden = id !== next;
  const starting = next === "idea";
  el("title").textContent = starting ? "Create a game" : "Publish a game";
  document.title = el("title").textContent + " · Livefire";
  el("intro").textContent = starting
    ? "Describe the game you want to make and get a starter prompt for your coding agent."
    : "Upload your browser game, try it, and publish a link. You can also list a game you already host.";
  el("briefPanel").hidden = !starting;
  el("listingPreview").hidden = starting;
  el("previousBuild").hidden = next !== "details" || !draft.previousBuild;
  el("toIdea").hidden = next !== "details" || !!draft.cid;
  el("retry").hidden = true;
  el("panelTitle").textContent = {
    idea: "Start with an idea",
    details: "Game listing",
    review: "Review your listing",
    result: "Publication status",
  }[next];
  el("phase").textContent = {
    idea: "Idea",
    details: draft.cid ? "Editing" : "Draft",
    review: "Review",
    result: "Written to repository",
  }[next];
  el("publicLink").hidden = true;
  el("publish").disabled = true;
  el("played").checked = false;
  note("");
}
function load(d) {
  el("buildFolder").value = "";
  el("buildEntry").replaceChildren();
  el("buildSummary").textContent = "";
  el("uploadBuild").disabled = true;
  el("downloadRelease").hidden = el("buildPreview").hidden = !d.hosted;
  if (d.hosted) el("buildPreview").href = d.hosted.preview;
  draft = d;
  el("pitch").value = d.pitch || "";
  el("multiplayer").checked = !!d.multiplayer;
  renderBrief();
  for (const id of textFields) el(id).value = d[id];
  el("art").value = "";
  // A reload resumes this editor. A new visit starts with an empty form.
  history.replaceState({ ...history.state, livefireDraft: d.id }, "");
  library();
  display();
  if (d.cid && !d.dirty) result();
  else show(d.step === "idea" ? "idea" : "details");
}
function edit() {
  show("details");
  el("panelTitle").focus();
}
function change() {
  draft.dirty = true;
  persist();
  display();
}
for (const id of textFields)
  el(id).oninput = () => {
    draft[id] = el(id).value;
    if (id === "url" && draft.hosted?.url !== draft.url) {
      delete draft.hosted;
      el("downloadRelease").hidden = el("buildPreview").hidden = true;
    }
    el(id).setCustomValidity("");
    change();
  };
function buildPrompt() {
  const idea = (draft.pitch || "").trim();
  if (!idea) return "";
  const firstPlay = draft.multiplayer
    ? "Make the first round playable by two people in two local browser tabs. Use the Livefire SDK where it fits. Its examples and agent docs are at " + new URL("/llms.txt", location.origin).href + "."
    : "Make a single-player browser prototype with one complete playable round.";
  return [
    "Build a browser game with me.",
    idea,
    firstPlay,
    "Export a folder with index.html, relative asset paths, and all scripts and images. For shared turn-based state the hosted player provides livefire.newRoom(), readRoom(id) and writeRoom(id,version,state).",
    "Implement the first version in this folder and start a local preview. Tell me where to open it, the controls, and one thing to try. Let me play it before adding more features.",
  ].join("\n\n");
}
function renderBrief() {
  const prompt = buildPrompt();
  el("briefText").textContent =
    prompt ||
    "Your idea and the instructions for your coding agent will appear here.";
  el("copyBrief").disabled = !prompt;
}
function saveIdea() {
  draft.pitch = el("pitch").value;
  draft.multiplayer = el("multiplayer").checked;
  renderBrief();
  persist();
  note("");
}
el("pitch").oninput = saveIdea;
el("multiplayer").onchange = saveIdea;
el("copyBrief").onclick = async () => {
  try {
    await navigator.clipboard.writeText(buildPrompt());
    note("Prompt copied. Paste it into your coding agent to start building.");
  } catch {
    const range = document.createRange();
    range.selectNodeContents(el("briefText"));
    const selection = window.getSelection();
    selection.removeAllRanges();
    selection.addRange(range);
    note(
      "The prompt is selected. Copy it and paste it into your coding agent.",
    );
  }
};
el("toListing").onclick = () => {
  draft.step = "listing";
  persist();
  edit();
};
el("toIdea").onclick = () => {
  draft.step = "idea";
  persist();
  show("idea");
  el("pitch").focus();
};
function dataUrl(file) {
  return new Promise((resolve, reject) => {
    const read = new FileReader();
    read.onload = () => resolve(read.result);
    read.onerror = reject;
    read.readAsDataURL(file);
  });
}
el("art").onchange = async () => {
  const file = el("art").files[0],
    current = draft;
  if (!file) return;
  if (
    !["image/webp", "image/jpeg", "image/png"].includes(file.type) ||
    file.size > 256 * 1024
  ) {
    el("art").value = "";
    note("Choose a PNG, JPEG or WebP of 256 KiB or less.");
    return;
  }
  try {
    const image = await dataUrl(file);
    if (current === draft) {
      draft.art = image;
      change();
      note("");
    }
  } catch {
    note("The cover could not be read. Choose the file again.");
  }
};
el("clearArt").onclick = () => {
  draft.art = draft.artUrl = null;
  draft.keepIcon = false;
  el("art").value = "";
  change();
};
el("drafts").onchange = () => {
  const chosen = savedDrafts().find((d) => d.id === el("drafts").value);
  if (chosen) load(chosen);
};
el("newGame").onclick = () => {
  load(empty());
  persist();
  el("pitch").focus();
};
function lockAccount(value) {
  el("accountOut").disabled =
    el("changePublisher").disabled =
    el("linkLogin").disabled =
      value;
  el("publisherChoice").inert = value;
  el("publishedLibrary").inert = value;
}
function lock(value) {
  lockAccount(value);
  busy = value;
  for (const id of [
    "drafts",
    "newGame",
    "publish",
    "back",
    "edit",
    "remove",
    "verify",
    "played",
    "retry",
  ])
    el(id).disabled = value;
  el("publish").disabled = value || !connected || !el("played").checked;
}
const hostedDirectory = !["localhost", "127.0.0.1", "[::1]"].includes(new URL(window.hub.node).hostname);
async function directory(path, sync = false) {
  const endpoint = hostedDirectory
    ? path.replace("/v1/games", "/api/games")
    : window.hub.node + path;
  const response = await fetch(endpoint, {
    method: sync && hostedDirectory ? "POST" : "GET",
    cache: "no-store",
    signal: AbortSignal.timeout(6500),
  });
  if (response.status === 404 && path.startsWith("/v1/games/")) return null;
  if (!response.ok) throw Error("Directory unavailable");
  return response.json();
}
async function review() {
  show("review");
  el("panelTitle").focus();
  const test = draft.hosted?.preview || playUrl().href;
  el("testUrl").href = test;
  el("testUrl").textContent = test;
  el("owner").textContent = "Checking the games hub…";
  const sequence = refresh;
  try {
    const catalog = await directory("/v1/games?limit=1");
    if (!Array.isArray(catalog?.items)) throw Error("Directory unavailable");
  } catch {
    if (sequence !== refresh) return;
    el("owner").textContent = "Publisher connection pending";
    note(
      "The public directory is unavailable. Your draft is saved here. Retry when the hub is online.",
    );
    el("retry").hidden = false;
    return;
  }
  if (sequence !== refresh) return;
  directoryReady = true;
  reviewAccount(account.current);
}
function reviewAccount(who) {
  if (!directoryReady) return;
  connected = !!who && (!draft.owner || who.did === draft.owner);
  reviewOwner = connected ? who.did : null;
  el("owner").textContent = connected
    ? "@" + (who.handle || who.did) + " · " + who.did
    : "Sign in as the owner of this listing (" + draft.owner + ").";
  el("publish").textContent = draft.cid ? "Publish changes" : "Publish game";
  el("publish").disabled = busy || !connected || !el("played").checked;
}
el("details").onsubmit = (e) => {
  e.preventDefault();
  const checks = {
    name:
      !draft.name.trim() || bytes(draft.name.trim()) > 64
        ? "Enter a name of 1–64 UTF-8 bytes."
        : "",
    tagline:
      bytes(draft.tagline) > 160
        ? "Shorten the tagline to 160 UTF-8 bytes."
        : "",
    url: !playUrl()
      ? "Enter a public HTTPS URL without embedded credentials."
      : "",
    tags:
      tags().length > 8 || tags().some((t) => t.length > 24)
        ? "Use up to eight tags, each 24 characters or fewer."
        : "",
  };
  for (const [id, message] of Object.entries(checks))
    el(id).setCustomValidity(message);
  if (!playUrl()) {
    note("Upload your game folder or enter its existing HTTPS address.");
    return;
  }
  if (el("details").reportValidity() && persist()) review();
};
el("previousBuild").onclick = () => {
  if (!draft.previousBuild) return;
  draft.hosted = draft.previousBuild;
  draft.url = el("url").value = draft.hosted.url;
  el("url").setCustomValidity("");
  el("buildPreview").href = draft.hosted.preview;
  el("downloadRelease").hidden = el("buildPreview").hidden = false;
  change();
  note("Previous build selected. Try the preview, then publish to restore it.");
};
el("back").onclick = edit;
el("edit").onclick = edit;
el("retry").onclick = review;
el("played").onchange = () => lock(false);
function payload() {
  const art = draft.art;
  return {
    name: draft.name.trim(),
    tagline: draft.tagline.trim(),
    playUrl: playUrl().href,
    tags: tags(),
    icon: art
      ? { mimeType: art.slice(5, art.indexOf(";")), base64: art.split(",")[1] }
      : null,
    editCard: true,
    keepIcon: !!draft.keepIcon && !draft.art,
    rkey: draft.key,
    expectedCid: draft.cid,
    build: draft.hosted?.ref,
  };
}
el("publish").onclick = async () => {
  if (busy || !connected || !el("played").checked) return;
  lock(true);
  note("Writing the listing to your repository…");
  try {
    const who = await account.authorize(draft.owner || reviewOwner);
    if (who.did !== reviewOwner || (draft.owner && draft.owner !== who.did))
      throw Error("Sign in to the account that owns this listing.");
    draft.owner = who.did;
    draft.key ??= window.hub.newKey();
    if (!persist())
      throw Error(
        "Allow browser storage to keep the listing address for retries.",
      );
    const written = await call("publish", payload());
    if (draft.publishedBuild?.ref.cid !== draft.hosted?.ref.cid) {
      draft.previousBuild = draft.publishedBuild || null;
      draft.publishedBuild = draft.hosted || null;
    }
    draft.cid = written.cid;
    draft.uri = written.uri;
    draft.dirty = false;
    persist();
    result();
  } catch (e) {
    note("Publication could not be confirmed. " + String(e.message || e));
  } finally {
    lock(false);
  }
};
async function verify() {
  const sequence = ++refresh,
    path =
      "/v1/games/" +
      encodeURIComponent(draft.owner) +
      "/" +
      encodeURIComponent(draft.key);
  el("verify").disabled = true;
  el("publicLink").hidden = true;
  el("phase").textContent = "Written to repository";
  el("resultText").textContent =
    "Your repository has saved this revision. Waiting for the public directory to index it.";
  for (const delay of [0, 750, 1500, 3000]) {
    if (delay) await pause(delay);
    if (sequence !== refresh) return;
    try {
      const found = await directory(path, !!account.current.external);
      if (sequence !== refresh) return;
      if (found?.game?.cid === draft.cid && found.game.uri === draft.uri) {
        el("phase").textContent = "Listed";
        el("resultText").textContent =
          "Your game is visible in the public directory.";
        el("publicLink").href = el("hubLink").href;
        el("publicLink").hidden = false;
        break;
      }
    } catch {
      if (sequence !== refresh) return;
      break;
    }
  }
  if (sequence === refresh) el("verify").disabled = false;
}
function result() {
  show("result");
  el("uri").textContent = draft.uri;
  el("playGame").href = playUrl().href;
  el("resultText").textContent =
    "Your repository has saved this revision. Waiting for the public directory to index it.";
  verify();
}
el("verify").onclick = verify;
el("remove").onclick = async () => {
  if (busy || !draft.key) return;
  lock(true);
  ++refresh;
  try {
    const who = await account.authorize(draft.owner || reviewOwner);
    if (who.did !== draft.owner)
      throw Error("Sign in to the account that owns this listing.");
    await call("unpublish", { rkey: draft.key, expectedCid: draft.cid });
    if (who.external && hostedDirectory) {
      await directory(
        "/v1/games/" + encodeURIComponent(who.did) + "/" + draft.key,
        true,
      ).catch(() => null);
    }
    Object.assign(draft, {
      cid: null,
      uri: null,
      key: null,
      owner: account.current.did,
      previousBuild: null,
      publishedBuild: null,
      dirty: true,
    });
    if (draft.hosted) {
      delete draft.hosted;
      draft.url = el("url").value = "";
      el("downloadRelease").hidden = el("buildPreview").hidden = true;
    }
    persist();
    edit();
    note(
      "Listing removed from your repository. The directory will follow. Your draft is still here.",
    );
  } catch (e) {
    note(String(e.message || e));
  } finally {
    lock(false);
  }
};
function bindPublishedLibrary() {
  let cursor;
  async function list(more) {
    const who = account.current;
    if (!who) return;
    const status = el("publishedStatus"),
      ul = el("publishedList");
    if (!more) {
      cursor = null;
      ul.replaceChildren();
    }
    el("publishedLoad").disabled = true;
    el("publishedMore").hidden = true;
    status.textContent = "Reading your game listings…";
    try {
      const { buildCollection: collection, gameUrl } = window.hub;
      const page = await call("listPublished", { cursor });
      if (who !== account.current) return;
      for (const row of page.records) {
        const { key, value } = row;
        const item = document.createElement("li"),
          button = document.createElement("button");
        button.className = "text";
        button.textContent = value.name;
        button.onclick = () => {
          if (who !== account.current) return;
          const local = savedDrafts().find(
            (d) => d.owner === who.did && d.key === key,
          );
          if (local?.dirty) {
            load(local);
            edit();
            note("Opened your local edits.");
            return;
          }
          const d = {
            ...empty(),
            id: local?.id || crypto.randomUUID(),
            step: "listing",
            owner: who.did,
            key,
            cid: row.cid,
            uri: row.uri,
            name: value.name,
            tagline: value.tagline || "",
            tags: (value.tags || []).join(", "),
            url: row.url,
            keepIcon: !!value.icon,
          };
          if (
            value.icon?.ref?.$link &&
            ["image/png", "image/jpeg", "image/webp"].includes(
              value.icon.mimeType,
            )
          ) {
            const blob = new URL("/xrpc/com.atproto.sync.getBlob", who.pdsUrl);
            blob.search = new URLSearchParams({
              did: who.did,
              cid: value.icon.ref.$link,
            });
            d.artUrl = blob.href;
          }
          const buildBase = "at://" + who.did + "/" + collection + "/";
          if (value.build?.uri?.startsWith(buildBase) && value.build.cid) {
            const buildKey = value.build.uri.slice(buildBase.length);
            if (
              /^[a-f0-9]{32}$/.test(buildKey) &&
              d.url === gameUrl("g", who.did, key)
            ) {
              d.hosted = d.publishedBuild = {
                ref: value.build,
                url: d.url,
                preview:
                  gameUrl("b", who.did, buildKey) + "preview/" + key + "/",
              };
            }
          }
          load(d);
          persist();
          edit();
        };
        item.append(button);
        ul.append(item);
      }
      cursor = page.cursor;
      el("publishedMore").hidden = !cursor;
      status.textContent = ul.childElementCount
        ? "Choose a listing to edit."
        : "You have no published games yet.";
    } catch (error) {
      if (who === account.current)
        status.textContent = error.message || String(error);
    } finally {
      el("publishedLoad").disabled = false;
    }
  }
  el("publishedLoad").onclick = () => list(false);
  el("publishedMore").onclick = () => list(true);
}
export function startPublisher(publisherAccount) {
  el("downloadRelease").onclick = async () => {
    const hosted = draft.hosted,
      button = el("downloadRelease");
    if (!hosted) return;
    button.disabled = true;
    try {
      await call("downloadRelease", {
        ref: hosted.ref,
        name: draft.name || "game",
      });
    } catch (error) {
      el("buildSummary").textContent =
        error.message || "Could not download this release.";
    } finally {
      button.disabled = false;
    }
  };
  account = publisherAccount;
  const workerPrompt = el("workerPrompt");
  workerPrompt.value =
    "Add a Livefire ABI 1 Wasm worker to my browser game. Follow " +
    new URL("./worker-guide.md", location.href).href +
    ". Ask which operations need a private API, durable progress or a public ruling. Declare who can run each operation and only the permissions it uses. Keep provider credentials in publisher bindings. Validate the built Wasm, exercise it locally, and give me the single release folder to upload.";
  el("copyWorkerPrompt").onclick = async () => {
    try {
      await navigator.clipboard.writeText(workerPrompt.value);
      el("workerCopyStatus").textContent = "Copied.";
    } catch {
      workerPrompt.focus();
      workerPrompt.select();
      el("workerCopyStatus").textContent = "Instructions selected for copying.";
    }
  };
  bindPublishedLibrary();
  window.hub.bindUpload({
    authorize: async (owner) => account.authorize(owner),
    lockDraft() {
      lockAccount(true);
      el("details").inert = true;
      el("drafts").disabled =
        el("newGame").disabled =
        el("toIdea").disabled =
          true;
      return draft;
    },
    begin(did) {
      if (draft.owner && draft.owner !== did)
        throw Error("Sign in to the account that owns this listing.");
      draft.owner = did;
      draft.key ??= window.hub.newKey();
      if (!persist()) throw Error("Save the draft before uploading.");
    },
    active: (original) => original === draft,
    finish(hosted) {
      draft.hosted = hosted;
      draft.url = el("url").value = hosted.url;
      el("url").setCustomValidity("");
      el("buildPreview").href = hosted.preview;
      el("downloadRelease").hidden = el("buildPreview").hidden = false;
      change();
    },
    done() {
      lockAccount(false);
      el("details").inert = false;
      el("drafts").disabled =
        el("newGame").disabled =
        el("toIdea").disabled =
          false;
    },
  });
  prefix = "livefire.listing." + window.hub.node + "|";
  el("hubLink").href =
    hostedDirectory ? "/" : window.hub.node + "/hub/";
  el("hubLink").hidden = false;
  const remembered = history.state?.livefireDraft;
  const active = remembered && savedDrafts().find((d) => d.id === remembered);
  const entry = new URL(location.href);
  if (entry.searchParams.get("start") === "idea") {
    load(active?.step === "idea" ? active : empty());
    entry.searchParams.delete("start");
    history.replaceState(history.state, "", entry.href);
    el("pitch").focus();
    return;
  }
  load(active || { ...empty(), step: "listing" });
  el("title").focus();
}

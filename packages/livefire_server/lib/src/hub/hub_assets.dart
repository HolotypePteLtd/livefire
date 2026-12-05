/// The hub page's static assets, embedded in the node binary like the
/// panel's (no build step, no file IO, same-origin). Vanilla HTML/CSS/JS,
/// no inline script or style — the CSP the page is served with leaves a
/// reflected value nowhere to execute, and every record field is written
/// through `textContent` anyway. Visual conventions follow the panel and
/// the docs site.
library;

/// [docsUrl] links the publish box to the documentation when configured.
String hubPageHtml(String? docsUrl) =>
    '''
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Livefire — games hub</title>
<link rel="stylesheet" href="/hub/hub.css?v=1">
<link rel="icon" href="data:,">
</head>
<body>
<header class="top">
  <span class="logo">Live<span class="accent">fire</span> <span class="dim">games hub</span></span>
  <span class="tagline">Publish your game. Players own their data.</span>
</header>
<main>
  <section class="publish">
    <div class="publish-copy">
      <h2>List your game</h2>
      <p>A published game is a record in <em>your</em> repository
        (<code>sg.com.holotype.game.catalog</code>), not in Livefire. The hub
        indexes the network; deleting the record delists the game; rooms you
        tag with it are counted live. One call from the SDK:</p>
      <pre><code>await HubPublisher().publish(me, GameListing(
  name: 'Rocket League of Zombies',
  tagline: 'Two-minute matches.',
  playUrl: Uri.parse('https://play.example/rocket'),
  icon: HubImage(iconPng), players: (min: 2, max: 4),
  updatedAt: DateTime.now()));</code></pre>
      ${docsUrl == null ? '' : '<p><a class="docs" href="$docsUrl" rel="noopener">Read the hub docs →</a></p>'}
    </div>
  </section>
  <div class="columns">
    <section class="directory" aria-labelledby="games-title">
      <div class="section-head">
        <h2 id="games-title">Games</h2>
        <form id="tagForm" class="tagForm" autocomplete="off">
          <input id="tag" type="text" placeholder="filter by tag" spellcheck="false" aria-label="Filter by tag">
          <button type="submit">Filter</button>
          <button type="button" id="clearTag" hidden>Clear</button>
        </form>
      </div>
      <p id="empty" class="empty" hidden>No games listed yet${docsUrl == null ? '' : ' — be the first'}.</p>
      <div id="games" class="cards"></div>
      <p class="more"><button type="button" id="more" hidden>Load more</button></p>
    </section>
    <aside class="feed" aria-labelledby="activity-title">
      <h2 id="activity-title">Recent activity</h2>
      <ol id="activity" class="activity"></ol>
      <p class="more"><button type="button" id="moreActivity" hidden>Older</button></p>
    </aside>
  </div>
</main>
<script src="/hub/app.js"></script>
</body>
</html>
''';

const String hubCss = r'''
:root {
  --bg: #0b0d12; --panel: #12151d; --panel-2: #171b25;
  --text: #edf1f7; --muted: #97a1b5; --faint: #74809a;
  --ember: #f5a54a; --cyan: #57c8de; --green: #57d9a3; --red: #e06c75;
  --line: #242b3a;
  --mono: ui-monospace, "SF Mono", Menlo, Consolas, monospace;
  --sans: ui-sans-serif, system-ui, -apple-system, "Segoe UI", Roboto, sans-serif;
}
* { box-sizing: border-box; }
body { margin: 0; background: var(--bg); color: var(--text); font: 15px/1.5 var(--sans); }
a { color: var(--cyan); }
.top {
  display: flex; align-items: baseline; justify-content: space-between; gap: 1rem;
  padding: 0.8rem 1.2rem; border-bottom: 1px solid var(--line); background: var(--panel);
  flex-wrap: wrap;
}
.logo { font-family: var(--mono); font-weight: 700; letter-spacing: 0.02em; }
.logo .accent { color: var(--ember); }
.dim { color: var(--faint); font-weight: 400; }
.tagline { color: var(--muted); font-size: 0.95rem; }
main { max-width: 1180px; margin: 1.5rem auto 4rem; padding: 0 1rem; display: grid; gap: 1.4rem; }
h2 {
  margin: 0 0 0.4rem; font-size: 0.95rem; font-family: var(--mono);
  letter-spacing: 0.04em; text-transform: uppercase; color: var(--ember);
}
.publish {
  background: var(--panel); border: 1px solid var(--line); border-radius: 10px;
  padding: 1.1rem 1.3rem;
}
.publish p { margin: 0.3rem 0; color: var(--muted); }
.publish em { color: var(--text); font-style: normal; }
code, pre { font-family: var(--mono); font-size: 0.82rem; }
pre {
  background: var(--bg); border: 1px solid var(--line); border-radius: 8px;
  padding: 0.8rem 1rem; overflow-x: auto; color: var(--text); margin: 0.7rem 0;
}
.docs { font-weight: 600; }
.columns { display: grid; grid-template-columns: minmax(0, 3fr) minmax(260px, 2fr); gap: 1.4rem; }
@media (max-width: 860px) { .columns { grid-template-columns: 1fr; } }
.section-head { display: flex; align-items: center; justify-content: space-between; gap: 1rem; flex-wrap: wrap; }
.tagForm { display: flex; gap: 0.5rem; align-items: center; }
input[type="text"] {
  background: var(--bg); color: var(--text); border: 1px solid var(--line);
  border-radius: 6px; padding: 0.4rem 0.7rem; font: 0.9rem var(--mono); min-width: 200px;
}
input[type="text"]:focus { outline: 1px solid var(--cyan); }
button {
  background: transparent; color: inherit; border: 1px solid currentColor;
  border-radius: 999px; padding: 0.4rem 0.9rem; cursor: pointer; font: inherit; font-size: 0.9rem;
}
button:hover:not(:disabled) { background: var(--ember); color: var(--white, #fff); border-color: var(--ember); }
.cards { display: grid; grid-template-columns: repeat(auto-fill, minmax(250px, 1fr)); gap: 1rem; }
.card {
  background: var(--panel); border: 1px solid var(--line); border-radius: 10px;
  padding: 1rem; display: grid; grid-template-columns: 64px 1fr; gap: 0.9rem;
}
.card .art {
  width: 64px; height: 64px; border-radius: 10px; background: var(--panel-2);
  display: grid; place-items: center; overflow: hidden;
  font: 700 1.5rem var(--mono); color: var(--ember);
}
.card .art img { width: 100%; height: 100%; object-fit: cover; display: block; }
.card h3 { margin: 0; font-size: 1.05rem; }
.card .tagline { color: var(--muted); font-size: 0.9rem; margin: 0.2rem 0 0.5rem; }
.chips { display: flex; gap: 0.35rem; flex-wrap: wrap; margin: 0 0 0.6rem; }
.chip {
  font: 0.72rem var(--mono); color: var(--cyan); border: 1px solid var(--line);
  border-radius: 999px; padding: 0.1rem 0.55rem; cursor: pointer; background: var(--bg);
}
.card .foot { display: flex; gap: 0.8rem; align-items: center; flex-wrap: wrap; font-size: 0.85rem; }
.playing { color: var(--green); font-family: var(--mono); font-size: 0.8rem; }
.playing::before { content: "●"; margin-right: 0.3rem; }
.card .links { grid-column: 1 / -1; display: flex; gap: 0.8rem; flex-wrap: wrap; align-items: center; }
.card .links a.button { text-decoration: none; border: 1px solid var(--ember); color: var(--ember); border-radius: 999px; padding: 0.35rem 0.9rem; font-size: 0.9rem; }
.card .links a.button:hover { background: var(--ember); color: #fff; }
.card .links a.watch { color: var(--cyan); font-size: 0.9rem; }
.developer { color: var(--faint); font: 0.75rem var(--mono); overflow-wrap: anywhere; }
.empty { color: var(--muted); }
.more { text-align: center; }
.feed { background: var(--panel); border: 1px solid var(--line); border-radius: 10px; padding: 1.1rem 1.2rem; align-self: start; }
.activity { list-style: none; margin: 0; padding: 0; display: grid; gap: 0.8rem; }
.activity li { border-left: 2px solid var(--line); padding-left: 0.8rem; }
.activity .kind { font: 0.72rem var(--mono); color: var(--cyan); text-transform: uppercase; letter-spacing: 0.04em; }
.activity .title { margin: 0.1rem 0; }
.activity .detail, .activity .when { color: var(--muted); font-size: 0.85rem; margin: 0; }
.activity .when { font-family: var(--mono); font-size: 0.75rem; margin-top: 0.15rem; }
.status { position: fixed; bottom: 1rem; left: 50%; transform: translateX(-50%);
  background: var(--panel-2); border: 1px solid var(--line); border-radius: 999px;
  padding: 0.4rem 1rem; color: var(--muted); font: 0.85rem var(--mono); }
.status:empty { display: none; }
''';

const String hubAppJs = r'''
// The hub page: the node's directory (/v1/games, /v1/activity) rendered as
// cards and a feed. Every field is set through textContent; records are
// other people's data.
const games = document.getElementById("games"),
  activity = document.getElementById("activity"),
  more = document.getElementById("more"),
  moreActivity = document.getElementById("moreActivity"),
  empty = document.getElementById("empty"),
  tagInput = document.getElementById("tag"),
  clearTag = document.getElementById("clearTag"),
  status = (() => {
    const el = document.createElement("div");
    el.className = "status";
    el.setAttribute("role", "status");
    document.body.append(el);
    return el;
  })();
let tag = new URLSearchParams(location.search).get("tag") || "",
  cursor = null,
  activityCursor = null;
if (tag) {
  tagInput.value = tag;
  clearTag.hidden = false;
}
function say(text) {
  status.textContent = text;
  clearTimeout(say.timer);
  say.timer = setTimeout(() => (status.textContent = ""), 6000);
}
function node(tag, cls, text) {
  const el = document.createElement(tag);
  if (cls) el.className = cls;
  if (text !== undefined && text !== null) el.textContent = String(text);
  return el;
}
async function get(path) {
  const response = await fetch(path, { cache: "no-store" });
  const body = await response.json().catch(() => ({}));
  if (!response.ok) throw Error((body.error && body.error.message) || "Request failed.");
  return body;
}
function when(iso) {
  const seconds = (Date.now() - Date.parse(iso)) / 1000;
  if (!Number.isFinite(seconds)) return "";
  if (seconds < 60) return "just now";
  if (seconds < 3600) return Math.floor(seconds / 60) + " min ago";
  if (seconds < 86400) return Math.floor(seconds / 3600) + " h ago";
  return new Date(iso).toLocaleDateString();
}
function card(game) {
  const record = game.record || {};
  const el = node("article", "card");
  el.dataset.uri = game.uri;
  const art = node("div", "art");
  if (game.iconUrl) {
    const img = node("img");
    img.src = game.iconUrl;
    img.alt = "";
    img.loading = "lazy";
    img.onerror = () => img.remove();
    art.append(img);
  } else art.textContent = (record.name || "?").slice(0, 1).toUpperCase();
  const body = node("div");
  body.append(node("h3", null, record.name));
  if (record.tagline) body.append(node("p", "tagline", record.tagline));
  if (record.tags && record.tags.length) {
    const chips = node("div", "chips");
    for (const t of record.tags.slice(0, 5)) {
      const chip = node("span", "chip", t);
      chip.onclick = () => {
        tag = t;
        tagInput.value = t;
        clearTag.hidden = false;
        load();
      };
      chips.append(chip);
    }
    body.append(chips);
  }
  const foot = node("div", "foot");
  const playing = node("span", "playing");
  playing.hidden = true;
  foot.append(playing);
  if (record.players) foot.append(node("span", "developer", record.players.min === record.players.max ? record.players.min + " players" : record.players.min + "–" + record.players.max + " players"));
  body.append(foot, node("div", "developer", game.did));
  el.append(art, body);
  const links = node("div", "links");
  const play = node("a", "button", "Play");
  play.href = record.playUrl;
  play.target = "_blank";
  play.rel = "noopener noreferrer";
  links.append(play);
  if (record.spectateUrl) {
    const watch = node("a", "watch", "Watch");
    watch.href = record.spectateUrl;
    watch.target = "_blank";
    watch.rel = "noopener noreferrer";
    links.append(watch);
  }
  el.append(links);
  return el;
}
function setPlaying(el, game) {
  const playing = el.querySelector(".playing");
  if (game.playingNow > 0) {
    playing.hidden = false;
    playing.textContent = game.playingNow + " playing now";
  } else playing.hidden = true;
}
async function load(append) {
  if (!append) {
    cursor = null;
    games.replaceChildren();
  }
  const query = new URLSearchParams({ limit: "24" });
  if (tag) query.set("tag", tag);
  if (append && cursor) query.set("cursor", cursor);
  const page = await get("/v1/games?" + query);
  for (const game of page.items) games.append(card(game));
  cursor = page.cursor || null;
  more.hidden = !cursor;
  empty.hidden = games.childElementCount > 0;
  history.replaceState(null, "", tag ? "?tag=" + encodeURIComponent(tag) : location.pathname);
}
async function loadActivity(append) {
  if (!append) {
    activityCursor = null;
    activity.replaceChildren();
  }
  const query = new URLSearchParams({ limit: "20" });
  if (append && activityCursor) query.set("cursor", activityCursor);
  const page = await get("/v1/activity?" + query);
  for (const item of page.items) {
    const li = node("li");
    li.append(node("div", "kind", (item.gameName ? item.gameName + " · " : "") + item.kind));
    li.append(node("p", "title", item.title));
    if (item.detail) li.append(node("p", "detail", item.detail));
    const whenEl = node("p", "when", when(item.at));
    whenEl.dataset.at = item.at;
    li.append(whenEl);
    if (item.spectateUrl) {
      const watch = node("a", "watch", "Watch");
      watch.href = item.spectateUrl;
      watch.target = "_blank";
      watch.rel = "noopener noreferrer";
      li.append(watch);
    }
    activity.append(li);
  }
  activityCursor = page.cursor || null;
  moreActivity.hidden = !activityCursor;
}
// "N playing now" follows the live rooms: refresh the first page's counts
// without touching the cards the visitor is reading.
async function refreshPlaying() {
  try {
    const page = await get("/v1/games?limit=50" + (tag ? "&tag=" + encodeURIComponent(tag) : ""));
    const byUri = new Map(page.items.map((g) => [g.uri, g]));
    for (const el of games.children) {
      const game = byUri.get(el.dataset.uri);
      if (game) setPlaying(el, game);
    }
  } catch {}
}
async function refresh() {
  try {
    await Promise.all([load(false), loadActivity(false)]);
  } catch (e) {
    say(String(e.message || e));
  }
}
more.onclick = () => load(true).catch((e) => say(e.message));
moreActivity.onclick = () => loadActivity(true).catch((e) => say(e.message));
document.getElementById("tagForm").onsubmit = (event) => {
  event.preventDefault();
  tag = tagInput.value.trim();
  clearTag.hidden = !tag;
  load(false).catch((e) => say(e.message));
};
clearTag.onclick = () => {
  tag = "";
  tagInput.value = "";
  clearTag.hidden = true;
  load(false).catch((e) => say(e.message));
};
refresh();
setInterval(refreshPlaying, 15000);
''';

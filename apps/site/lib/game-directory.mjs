// The Pages handler and static-host fallback render the same public catalog.
const escapes = {
  "&": "&amp;",
  "<": "&lt;",
  ">": "&gt;",
  '"': "&quot;",
  "'": "&#39;",
};
const html = (value) =>
  String(value ?? "").replace(/[&<>"']/g, (c) => escapes[c]);

function webUrl(raw) {
  try {
    const url = new URL(raw);
    if (
      ["https:", "http:"].includes(url.protocol) &&
      !url.username &&
      !url.password
    )
      return url.href;
  } catch {}
  return null;
}
function directoryUrl(tag, cursor) {
  const query = new URLSearchParams();
  if (tag) query.set("tag", tag);
  if (cursor) query.set("cursor", cursor);
  return query.size ? "/?" + html(query.toString()) : "/";
}
function gameCard(game, featured) {
  const record = game.record;
  const play = webUrl(record?.playUrl);
  if (!play || !record?.name) return "";
  const name = html(record.name),
    watch = webUrl(record.spectateUrl);
  const artwork = webUrl(game.screenshots?.[0]) || webUrl(game.iconUrl);
  const image = artwork
    ? '<img src="' +
      html(artwork) +
      '" alt="' +
      "" +
      '" ' +
      (featured ? 'fetchpriority="high"' : 'loading="lazy"') +
      ' referrerpolicy="no-referrer">'
    : "";
  const tags = Array.isArray(record.tags) ? record.tags.slice(0, 5) : [];
  const players = record.players;
  const range =
    players && Number.isInteger(players.min) && Number.isInteger(players.max)
      ? (players.min === players.max
          ? players.min
          : players.min + "–" + players.max) + " players"
      : "";
  const details = [
    range,
    game.playingNow > 0 ? Number(game.playingNow) + " playing now" : "",
  ].filter(Boolean);
  const tagList = tags
    .map(
      (tag) =>
        `<li><a href="${directoryUrl(tag)}" aria-label="Browse games tagged ${html(tag)}">${html(tag)}</a></li>`,
    )
    .join("");
  const description = record.tagline || record.description;
  const classes = ["game", featured && "feature", artwork && "has-art"]
    .filter(Boolean)
    .join(" ");
  return `<article class="${classes}">
    <div class="game-info">
      ${tagList ? `<ul class="tags" aria-label="Game genres">${tagList}</ul>` : ""}
      <h2>${name}</h2>
      ${description ? `<p>${html(description)}</p>` : ""}
      <div class="game-actions">
        <a class="button play-button" href="${html(play)}">Play ${name}</a>
        ${watch ? `<a class="watch" href="${html(watch)}">Watch ${name}</a>` : ""}
      </div>
      ${details.length ? `<p class="game-meta">${details.map(html).join(" · ")}</p>` : ""}
    </div>
    ${image ? `<div class="game-art">${image}</div>` : ""}
  </article>`;
}
export async function renderDirectory(url, read = fetch) {
  const tag = (url.searchParams.get("tag") || "").trim().slice(0, 24);
  const cursor = (url.searchParams.get("cursor") || "").slice(0, 512);
  const api = new URL("/api/games", url);
  api.searchParams.set("limit", "24");
  if (tag) api.searchParams.set("tag", tag);
  if (cursor) api.searchParams.set("cursor", cursor);
  try {
    const response = await read(api, {
      signal: AbortSignal.timeout(6500),
      redirect: "manual",
    });
    if (!response.ok) throw Error("Catalog unavailable");
    const page = await response.json();
    if (!Array.isArray(page.items)) throw Error("Invalid catalog");
    const games = page.items.filter(
      (game) => game && game.record?.name && webUrl(game.record.playUrl),
    );
    const featured = !tag && !cursor;
    const filter =
      tag || cursor
        ? '<p class="filter-state">' +
          (tag
            ? "Games tagged <strong>" + html(tag) + "</strong>"
            : "More games") +
          ' · <a href="/">See all games</a></p>'
        : "";
    const cards = games
      .map((game, i) => gameCard(game, i === 0 && featured))
      .join("");
    const empty = tag
      ? "There are no published games with this tag."
      : "There are no games on this page.";
    const next =
      typeof page.cursor === "string" && page.cursor && page.cursor !== cursor
        ? '<a class="more-games" href="' +
          directoryUrl(tag, page.cursor) +
          '">More games</a>'
        : "";
    return (
      filter +
      (cards
        ? '<div class="game-grid">' + cards + "</div>"
        : '<p class="notice">' + empty + "</p>") +
      next
    );
  } catch {
    return (
      '<p class="notice" role="status">The game directory is temporarily unavailable. <a href="' +
      directoryUrl(tag, cursor) +
      '">Try again</a>.</p>'
    );
  }
}

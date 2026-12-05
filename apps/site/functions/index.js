import { directoryPage } from "../lib/federated-directory.mjs";
import { renderDirectory } from "../lib/game-directory.mjs";

// Serve playable links in the initial HTML, including to visitors without JS.
export async function onRequestGet({ request, next, env }) {
  const [page, games] = await Promise.all([
    next(),
    renderDirectory(new URL(request.url), (api) =>
      directoryPage(env.PUBLISHERS, api.searchParams, env),
    ),
  ]);
  if (!page.ok) return page;
  const response = new HTMLRewriter()
    .on("[data-directory]", {
      element(element) {
        element.setAttribute("data-rendered", "true");
        element.setInnerContent(games, { html: true });
      },
    })
    .transform(page);
  response.headers.set("Cache-Control", "no-store");
  response.headers.delete("ETag");
  return response;
}

import {
  directoryPage,
  gameDetail,
  syncGame,
} from "../../../lib/federated-directory.mjs";
export async function onRequest({ request, env, params }) {
  const url = new URL(request.url);
  let path;
  try {
    path = (params.path || []).map(decodeURIComponent);
  } catch {
    return new Response(null, { status: 400 });
  }
  try {
    if (!path.length && request.method === "GET")
      return await directoryPage(env.PUBLISHERS, url.searchParams, env);
    if (path.length === 2 && request.method === "GET")
      return await gameDetail(env.PUBLISHERS, path[0], path[1], env);
    if (
      path.length === 2 &&
      request.method === "POST" &&
      request.headers.get("Origin") === url.origin
    )
      return await syncGame(env.PUBLISHERS, path[0], path[1], env);
    return new Response(null, { status: 405 });
  } catch {
    return Response.json(
      {
        error:
          "The publisher repository or directory is temporarily unavailable.",
      },
      { status: 503 },
    );
  }
}

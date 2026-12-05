// Specific API handlers and the directory route take precedence. The release
// build excludes its static assets from Functions and sends other paths here.
export function onRequest({ request, env }) {
  const url = new URL("/404.html",request.url);
  return env.ASSETS.fetch(url).then(page => new Response(
    request.method === "HEAD" ? null : page.body,
    {status:404,headers:{"Content-Type":"text/html; charset=utf-8","Cache-Control":"no-store"}},
  ));
}

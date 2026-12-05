import { handleAuth } from "../../../lib/publisher-auth.mjs";
export function onRequest({ request, env, params }) {
  return handleAuth(request, env, params.action);
}

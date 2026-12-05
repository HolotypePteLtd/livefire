import { handleHandoff } from "../../../lib/agent-handoff.mjs";

export function onRequest({ request, params, env }) {
  return handleHandoff(request, params.action, env.PUBLISHERS);
}

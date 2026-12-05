import { assetUpload } from "../../../lib/game-assets.mjs";
export function onRequest({ request, env, params }) {
  return assetUpload(request, env, params.path || []);
}

import createRoutes from "../build/pages.mjs";
import { directoryPage, gameDetail, syncGame } from "./federated-directory.mjs";
import { renderDirectory } from "./game-directory.mjs";
import { handleAuth } from "./publisher-auth.mjs";
import { handleHandoff } from "./agent-handoff.mjs";
import { assetUpload } from "./game-assets.mjs";

export const { notFound, index, publisherAuth, agentAuth, assets, games } =
  createRoutes({
    directoryPage,
    gameDetail,
    syncGame,
    renderDirectory,
    handleAuth,
    handleHandoff,
    assetUpload,
    rewriteDirectory(page, html) {
      return new HTMLRewriter()
        .on("[data-directory]", {
          element(element) {
            element.setAttribute("data-rendered", "true");
            element.setInnerContent(html, { html: true });
          },
        })
        .transform(page);
    },
  });

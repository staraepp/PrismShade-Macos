import { useEffect, useState } from "react";

import { listEffectCatalog, type CatalogPack, type PresetList } from "./api";

// The effect catalog, read again whenever the presets change, so a page can tell whether the
// card offering missing packs shows and lay itself out around it.
export function useEffectCatalog(presets: PresetList | null): CatalogPack[] {
   const [catalog, setCatalog] = useState<CatalogPack[]>([]);

   useEffect(() => {
      listEffectCatalog()
         .then(setCatalog)
         .catch(() => setCatalog([]));
   }, [presets]);

   return catalog;
}

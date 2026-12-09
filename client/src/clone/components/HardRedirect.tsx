import { useEffect } from "react";

/**
 * A few pages (the landing, the 3D explorer, the older catalogue) are separate page loads, not routes of
 * this router. If a client-side link ever lands on one of them, reload the same URL so the right page
 * is served instead of the store's "not found".
 */
export function HardRedirect() {
  useEffect(() => {
    window.location.replace(window.location.pathname + window.location.search + window.location.hash);
  }, []);
  return null;
}

import { useCallback, useEffect, useRef, useState } from "react";

/**
 * Cloudflare Turnstile for the sign-in, sign-up and reset forms. Supabase Auth verifies the token
 * server-side once CAPTCHA protection is switched on in its dashboard. Without
 * VITE_TURNSTILE_SITE_KEY this renders nothing and never blocks a form.
 */
const SITE_KEY = import.meta.env.VITE_TURNSTILE_SITE_KEY as string | undefined;
const SCRIPT_SRC = "https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit";

interface Turnstile {
  render(el: HTMLElement, options: Record<string, unknown>): string;
  reset(id: string): void;
  remove(id: string): void;
}
declare global {
  interface Window {
    turnstile?: Turnstile;
  }
}

let loading: Promise<void> | null = null;
function loadScript(): Promise<void> {
  if (window.turnstile) return Promise.resolve();
  loading ??= new Promise<void>((resolve, reject) => {
    const script = document.createElement("script");
    script.src = SCRIPT_SRC;
    script.async = true;
    script.onload = () => resolve();
    script.onerror = () => {
      loading = null;
      script.remove();
      reject(new Error("captcha failed to load"));
    };
    document.head.appendChild(script);
  });
  return loading;
}

export function useCaptcha() {
  const [token, setToken] = useState<string>();
  const [failed, setFailed] = useState(false);
  // A callback ref (state), so the widget also mounts when the form appears after the first render.
  const [el, setEl] = useState<HTMLDivElement | null>(null);
  const widgetId = useRef<string | null>(null);

  useEffect(() => {
    if (!SITE_KEY || !el) return;
    let cancelled = false;
    loadScript().then(
      () => {
        if (cancelled || !window.turnstile) return;
        widgetId.current = window.turnstile.render(el, {
          sitekey: SITE_KEY,
          callback: (t: string) => setToken(t),
          "expired-callback": () => setToken(undefined),
          "error-callback": () => setToken(undefined),
        });
      },
      () => !cancelled && setFailed(true),
    );
    return () => {
      cancelled = true;
      if (widgetId.current) window.turnstile?.remove(widgetId.current);
      widgetId.current = null;
      setToken(undefined);
    };
  }, [el]);

  /** Tokens work once: call after every attempt. */
  const reset = useCallback(() => {
    setToken(undefined);
    if (widgetId.current) window.turnstile?.reset(widgetId.current);
  }, []);

  const widget = !SITE_KEY ? null : failed ? (
    <p role="alert" className="text-[13px] text-sale">The security check couldn't load. Check your connection or ad blocker and reload the page.</p>
  ) : (
    <div ref={setEl} />
  );

  return { token, ready: !SITE_KEY || !!token, reset, widget };
}

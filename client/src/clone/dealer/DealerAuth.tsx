import { createContext, useCallback, useContext, useEffect, useState, type ReactNode } from "react";
import type { Session } from "@supabase/supabase-js";
import { supabase } from "../lib/supabaseClient";
import { dealerBasename } from "./lib/media";

interface DealerAuthValue {
  /** False until the stored session has been restored — distinct from "signed out". */
  ready: boolean;
  signedIn: boolean;
  /** True for an admin-created temporary login: the dealer must choose their own password before anything else. */
  mustChangePassword: boolean;
  email: string | null;
  signIn: (email: string, password: string, captchaToken?: string) => Promise<{ error?: string }>;
  signOut: () => Promise<void>;
  requestReset: (email: string, captchaToken?: string) => Promise<void>;
  /** `signedOut` = the server replaced a temporary password, which ends every session. */
  setPassword: (password: string) => Promise<{ error?: string; signedOut?: boolean }>;
}

const Ctx = createContext<DealerAuthValue | null>(null);

/**
 * Deliberately NOT the storefront's AuthProvider: the dealer portal has no signup, no profiles/admin
 * lookups and no wishlist/cart sync — it only restores a Supabase session. Whether that session may
 * do anything is decided server-side by the `dealer-portal` function (dealer_users membership), never
 * by anything in this file.
 */
export function DealerAuthProvider({ children }: { children: ReactNode }) {
  const [session, setSession] = useState<Session | null>(null);
  const [ready, setReady] = useState(false);

  useEffect(() => {
    if (!supabase) {
      setReady(true);
      return;
    }
    let cancelled = false;
    supabase.auth.getSession().then(({ data }) => {
      if (cancelled) return;
      setSession(data.session);
      setReady(true);
    });
    const { data: sub } = supabase.auth.onAuthStateChange((_e, s) => setSession(s));
    return () => {
      cancelled = true;
      sub.subscription.unsubscribe();
    };
  }, []);

  const signIn = useCallback(async (email: string, password: string, captchaToken?: string) => {
    if (!supabase) return { error: "The portal isn't connected to its backend yet." };
    const { error } = await supabase.auth.signInWithPassword({ email: email.trim(), password, options: { captchaToken } });
    // One generic message — never reveals whether the account exists or is a dealer account.
    return error ? { error: "Invalid email or password" } : {};
  }, []);

  const signOut = useCallback(async () => {
    await supabase?.auth.signOut({ scope: "local" });
  }, []);

  const requestReset = useCallback(async (email: string, captchaToken?: string) => {
    if (!supabase) return;
    // Ignores the result on purpose: the same generic confirmation is shown whether or not the email exists.
    await supabase.auth.resetPasswordForEmail(email.trim(), { redirectTo: `${window.location.origin}${dealerBasename()}/reset-password`, captchaToken });
  }, []);

  const setPassword = useCallback(async (password: string) => {
    if (!supabase) return { error: "The portal isn't connected to its backend yet." };
    // A temporary password can only be replaced by the server, which also lifts the block on it.
    if (session?.user.app_metadata?.temp_password_issued_at) {
      const { error } = await supabase.functions.invoke("dealer-portal", { body: { action: "account.setInitialPassword", payload: { password } } });
      if (error) {
        const body = await (error as { context?: Response }).context?.json().catch(() => null);
        return { error: (body as { error?: { message?: string } } | null)?.error?.message ?? "Couldn't save your password — please try again" };
      }
      await supabase.auth.signOut({ scope: "local" });
      return { signedOut: true };
    }
    const { error } = await supabase.auth.updateUser({ password, data: { must_change_password: false } });
    return error ? { error: error.message } : {};
  }, [session]);

  const value: DealerAuthValue = {
    ready,
    signedIn: !!session,
    mustChangePassword: session?.user.user_metadata?.must_change_password === true || !!session?.user.app_metadata?.temp_password_issued_at,
    email: session?.user.email ?? null,
    signIn,
    signOut,
    requestReset,
    setPassword,
  };
  return <Ctx.Provider value={value}>{children}</Ctx.Provider>;
}

export function useDealerAuth(): DealerAuthValue {
  const ctx = useContext(Ctx);
  if (!ctx) throw new Error("useDealerAuth must be used within DealerAuthProvider");
  return ctx;
}

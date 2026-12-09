import { useEffect, useRef, useState } from "react";
import { supabase } from "../../lib/supabaseClient";

/**
 * Subscribes to the dealer's private broadcast channel (`dealer-orders:{dealerId}`) for
 * "something changed, go refetch" signals — see `supabase/functions/_shared/dealer/deps.ts`
 * (SupabaseRealtime) and the RLS policy on `realtime.messages` in the order-tracking migration.
 * The broadcast payload itself is never trusted as data; it only triggers `onUpdate`.
 */
export function useDealerOrderRealtime(dealerId: string | null, onUpdate: () => void, onPayload?: (p: { orderId: string; status: string; cause?: "accepted" | "rejected" }) => void): { reconnecting: boolean } {
  const [reconnecting, setReconnecting] = useState(false);
  const cb = useRef(onUpdate);
  cb.current = onUpdate;
  const payloadCb = useRef(onPayload);
  payloadCb.current = onPayload;

  useEffect(() => {
    const client = supabase;
    if (!client || !dealerId) return;
    let dropped = false;
    const channel = client.channel(`dealer-orders:${dealerId}`, { config: { private: true } });
    channel
      .on("broadcast", { event: "order_updated" }, (msg) => {
        cb.current();
        payloadCb.current?.(msg.payload as { orderId: string; status: string; cause?: "accepted" | "rejected" });
      })
      // supabase-js retries with backoff by itself; this only reports the state and, once back,
      // refetches whatever was missed while the connection was down.
      .subscribe((status) => {
        if (status === "SUBSCRIBED") {
          if (dropped) cb.current();
          dropped = false;
          setReconnecting(false);
        } else if (status === "CHANNEL_ERROR" || status === "TIMED_OUT") {
          dropped = true;
          setReconnecting(true);
        }
      });
    return () => {
      client.removeChannel(channel);
    };
  }, [dealerId]);

  return { reconnecting };
}

/** Admin-side equivalent: a global "pending-order count changed" signal, no dealer scoping needed. */
export function useAdminPendingOrdersRealtime(enabled: boolean, onUpdate: () => void): void {
  const cb = useRef(onUpdate);
  cb.current = onUpdate;

  useEffect(() => {
    const client = supabase;
    if (!client || !enabled) return;
    const channel = client.channel("admin-dealer-orders", { config: { private: true } });
    channel.on("broadcast", { event: "pending_count_changed" }, () => cb.current()).subscribe();
    return () => {
      client.removeChannel(channel);
    };
  }, [enabled]);
}

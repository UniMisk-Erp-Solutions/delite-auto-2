import { useCallback, useEffect, useRef, useState } from "react";
import { Bell } from "lucide-react";
import { useNavigate } from "react-router-dom";
import { dealerApi, type NotificationItem } from "./lib/dealerApi";
import { useDealerOrderRealtime } from "./lib/realtime";
import { formatDateTime } from "./ui";

const EVENT_LABEL: Record<string, string> = {
  "order.accepted": "Order confirmed",
  "order.rejected": "Order rejected",
  "order.status_changed": "Order status updated",
};

/** Dealer-side bell: popover feed over the existing audit trail (no new notifications table),
 * kept live via the `dealer-orders:{dealerId}` broadcast channel. Read-state is a single
 * timestamp (`dealer_users.notifications_seen_before`), mirroring `sessions_revoked_before`. */
export function NotificationBell({ dealerId }: { dealerId: string }) {
  const navigate = useNavigate();
  const [items, setItems] = useState<NotificationItem[]>([]);
  const [open, setOpen] = useState(false);
  const rootRef = useRef<HTMLDivElement>(null);

  const load = useCallback(() => {
    dealerApi.notifications().then((res) => setItems(res.items)).catch(() => {});
  }, []);

  useEffect(() => {
    load();
  }, [load]);

  useDealerOrderRealtime(dealerId, load);

  useEffect(() => {
    if (!open) return;
    const onClick = (e: MouseEvent) => {
      if (rootRef.current && !rootRef.current.contains(e.target as Node)) setOpen(false);
    };
    const onKey = (e: KeyboardEvent) => e.key === "Escape" && setOpen(false);
    document.addEventListener("mousedown", onClick);
    document.addEventListener("keydown", onKey);
    return () => {
      document.removeEventListener("mousedown", onClick);
      document.removeEventListener("keydown", onKey);
    };
  }, [open]);

  const unreadCount = items.filter((i) => i.unread).length;

  const onToggle = () => {
    const next = !open;
    setOpen(next);
    if (next && unreadCount > 0) {
      dealerApi.markNotificationsSeen().then(load).catch(() => {});
    }
  };

  return (
    <div className="relative" ref={rootRef}>
      <button
        type="button"
        aria-haspopup="menu"
        aria-expanded={open}
        aria-label={`Notifications${unreadCount > 0 ? `, ${unreadCount} unread` : ""}`}
        onClick={onToggle}
        className="relative p-2.5 rounded-md hover:bg-steel-50"
      >
        <Bell className="w-5 h-5" />
        {unreadCount > 0 && <span className="absolute -top-0.5 -right-0.5 min-w-[18px] h-[18px] px-1 rounded-full text-[11px] leading-[18px] text-center text-white font-semibold bg-sale">{unreadCount}</span>}
      </button>
      {open && (
        <div role="menu" aria-label="Notifications" className="absolute right-0 mt-1 w-80 max-h-96 overflow-y-auto bg-white border border-line rounded-lg shadow-lift py-1 text-[13.5px] z-50">
          {items.length === 0 ? (
            <div className="px-3 py-6 text-center text-steel-500">No notifications yet</div>
          ) : (
            items.map((n) => (
              <button
                key={n.id}
                type="button"
                role="menuitem"
                onClick={() => {
                  setOpen(false);
                  if (n.orderId) navigate(`/orders/${n.orderId}`);
                }}
                className={`w-full text-left px-3 py-2.5 hover:bg-steel-50 border-b border-line last:border-0 flex items-start gap-2 ${n.unread ? "bg-[var(--dealer-accent)]/5" : ""}`}
              >
                {n.unread && <span className="mt-1.5 w-1.5 h-1.5 rounded-full bg-[var(--dealer-accent)] shrink-0" aria-hidden />}
                <span className="flex-1">
                  <span className="block font-medium">{EVENT_LABEL[n.event] ?? "Order update"}{n.orderNumber ? ` — ${n.orderNumber}` : ""}</span>
                  <span className="block text-[12px] text-steel-500">{formatDateTime(n.at)}</span>
                </span>
              </button>
            ))
          )}
        </div>
      )}
    </div>
  );
}

import { useCallback, useEffect, useState } from "react";
import { Link, useLocation } from "react-router-dom";
import clsx from "clsx";
import { useAuth } from "../../context/AuthContext";
import { matchNavLocation, tabsForRole } from "../services/adminAuth";
import { adminDealers } from "../pages/dealers/adminDealerApi";
import { useAdminPendingOrdersRealtime } from "../../dealer/lib/realtime";

/**
 * Tab bar for a sidebar item that groups several related pages (e.g. Homepage → Sections / Hero
 * banner / Promo banners). Rendered by AdminLayout above every page; shows nothing for single-page
 * items. Tabs are real links to each page's own URL, filtered to the signed-in role, so the browser's
 * back button, bookmarks and role checks work exactly as before.
 */
export function AdminTabs() {
  const { pathname } = useLocation();
  const { adminRole } = useAuth();
  const match = matchNavLocation(pathname);
  const tabs = match?.item.tabs ? tabsForRole(match.item, adminRole) : [];

  // Same "orders awaiting your decision" count as the sidebar's red Dealers badge (dealers.md) —
  // shown on the "Dealer orders" tab too when it's one of the tabs on screen.
  const showPendingBadge = tabs.some((t) => t.label === "Dealer orders");
  const [pendingCount, setPendingCount] = useState(0);
  const loadPendingCount = useCallback(() => {
    adminDealers.pendingCount().then((res) => setPendingCount(res.count)).catch(() => {});
  }, []);
  useEffect(() => {
    if (showPendingBadge) loadPendingCount();
  }, [showPendingBadge, loadPendingCount]);
  useAdminPendingOrdersRealtime(showPendingBadge, loadPendingCount);

  if (!match?.item.tabs || tabs.length < 2) return null;

  return (
    <nav aria-label={`${match.item.label} sections`} className="border-b border-line bg-white px-4 lg:px-8">
      <ul className="-mb-px flex gap-1 overflow-x-auto" style={{ scrollbarWidth: "none" }}>
        {tabs.map((tab) => {
          const active = match.tab?.path === tab.path;
          return (
            <li key={tab.path} className="shrink-0">
              <Link
                to={tab.path}
                aria-current={active ? "page" : undefined}
                className={clsx(
                  "inline-flex h-11 items-center gap-1.5 whitespace-nowrap border-b-2 px-3.5 text-[13.5px] font-medium transition-colors",
                  active ? "border-ink text-ink" : "border-transparent text-steel-500 hover:text-ink"
                )}
              >
                {tab.label}
                {tab.label === "Dealer orders" && pendingCount > 0 && (
                  <span
                    className="min-w-[18px] h-[18px] px-1 rounded-full text-[10.5px] leading-[18px] text-center font-semibold bg-sale text-white"
                    aria-label={`${pendingCount} order${pendingCount === 1 ? "" : "s"} awaiting your decision`}
                  >
                    {pendingCount}
                  </span>
                )}
              </Link>
            </li>
          );
        })}
      </ul>
    </nav>
  );
}

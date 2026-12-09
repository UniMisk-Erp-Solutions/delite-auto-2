import { useEffect, useRef, useState } from "react";
import { Link, useLocation, useNavigate } from "react-router-dom";
import { Heart, Search, ShoppingCart, User } from "lucide-react";
import clsx from "clsx";
import { useDealsCms } from "../hooks/useDealsCms";
import { track } from "../lib/analytics/client";
import { LanguageSwitcher } from "./LanguageSwitcher";
import { AnnouncementBar } from "./AnnouncementBar";
import type { AnnouncementContentOverride } from "./AnnouncementBar";
import { MobileCartAddedIndicator } from "./cart/MobileCartAddedIndicator";
import { useCart, CART_DRAWER_BREAKPOINT } from "../context/CartContext";
import { useAuth } from "../context/AuthContext";
import { useMediaQuery } from "../hooks/useMediaQuery";
import { useLang } from "../i18n/LanguageContext";
import { useSiteChromeCms } from "../hooks/useSiteChromeCms";
import { PagesMenu } from "../../components/PagesMenu";
import { BRAND } from "../../config.js";

/**
 * The store's top bar. It IS the Delite navbar (same markup + classes as the landing page's Nav in
 * src/Chrome.jsx, dark solid bar, Syne/Inter, one accent) with the store's pages added: the flat
 * links on wide screens, the full page list in the menu dropdown, plus search / language / wishlist /
 * account / cart. The links stay editable from Admin > Navigation (CMS), exactly like the original.
 */

/** Stable analytics surface code for a header link, derived from the destination so it keeps
 * working when the links are edited in Admin (Navigation). */
function navSurface(to: string): string {
  if (to.startsWith("/shop?vehicle=car")) return "nav_cars";
  if (to.startsWith("/shop?vehicle=bike")) return "nav_bikes";
  if (to === "/brands") return "nav_brands";
  if (to === "/deals" || to.includes("tag=bestseller")) return "nav_deals";
  if (to === "/about") return "nav_our_store";
  if (to === "/contact") return "nav_contact";
  return "nav_other";
}

/** Pages that live outside the store's router (landing, 3D explorer, our old catalogue, dealer portal)
 * need a real page load; everything else is a client-side route. */
const isHard = (to: string) => to === "/" || /^\/product(\?|#|$)/.test(to) || /^\/(catalogue|dealer)(\/|\?|#|$)/.test(to);

export interface NavItemContent {
  label: string;
  url: string;
  visible: boolean;
}

export interface HeaderContentOverride {
  announcement?: AnnouncementContentOverride;
  navItems?: NavItemContent[];
}

export function Header({
  contentOverride,
  previewMobileMenuOpen,
}: { contentOverride?: HeaderContentOverride; previewMobileMenuOpen?: boolean } = {}) {
  const [searchOpen, setSearchOpen] = useState(false);
  const [query, setQuery] = useState("");
  const headerRef = useRef<HTMLElement>(null);
  const { cartCount, wishlist, openCartDrawer, recentCartActivity } = useCart();
  const { session, configured: authConfigured } = useAuth();
  const { t } = useLang();
  const navigate = useNavigate();
  const location = useLocation();
  const currentPath = location.pathname + location.search;
  // Tablet/desktop: the cart button opens the drawer and stays on the page. Mobile: a plain /cart link.
  const isDrawerBreakpoint = useMediaQuery(CART_DRAWER_BREAKPOINT);

  // Publishes the bar's real height (announcement strip + nav row) so the page content can start right
  // below it, and sticky sidebars know where to stick. A ResizeObserver because the announcement is
  // CMS-driven and can change the height after first paint.
  useEffect(() => {
    const el = headerRef.current;
    if (!el) return;
    const update = () => document.documentElement.style.setProperty("--header-height", `${el.offsetHeight}px`);
    update();
    const observer = new ResizeObserver(update);
    observer.observe(el);
    return () => observer.disconnect();
  }, []);

  // One query covers the announcement bar and the nav-link overrides (the "site-chrome" CMS page).
  // `contentOverride` short-circuits it for the admin Navigation editor preview only.
  const { bySectionKey: chrome } = useSiteChromeCms();
  const announcementContent =
    contentOverride?.announcement ?? (chrome.get("announcement-bar")?.content as AnnouncementContentOverride | undefined) ?? {};
  const publishedNavItems =
    contentOverride?.navItems ?? (chrome.get("navigation")?.content.items as NavItemContent[] | undefined) ?? [];

  const defaultNavItems = [
    { to: "/product", label: t("nav.explorer") },
    { to: "/shop?vehicle=car", label: t("nav.cars") },
    { to: "/shop?vehicle=bike", label: t("nav.bikes") },
    { to: "/brands", label: t("nav.shopByBrands") },
    { to: "/deals", label: t("nav.dealsOffers") },
    { to: "/about", label: t("nav.ourStore") },
    { to: "/contact", label: t("nav.contact") },
  ];
  // The Deals & Offers link disappears when the client switches that page off in Admin > Website > Deals & Offers.
  const { pageEnabled: dealsEnabled } = useDealsCms();
  const navItems = (
    publishedNavItems.length > 0
      ? publishedNavItems.filter((i) => i.visible).map((i) => ({ to: i.url, label: i.label }))
      : defaultNavItems
  ).filter((i) => dealsEnabled || i.to !== "/deals");

  // Every page of the store, always reachable from the dropdown (and the only nav on small screens).
  const menuItems = [
    { href: "/", label: t("nav.home"), hard: true },
    { href: "/product", label: t("nav.explorer"), hard: true },
    { href: "/store", label: t("nav.storeHome") },
    { href: "/shop", label: t("nav.allProducts") },
    { href: "/cars", label: t("nav.carModels") },
    { href: "/brands", label: t("nav.shopByBrands") },
    ...(dealsEnabled ? [{ href: "/deals", label: t("nav.dealsOffers") }] : []),
    { href: "/about", label: t("nav.ourStore") },
    { href: "/blog", label: t("nav.blog") },
    { href: "/faq", label: t("nav.faqs") },
    { href: "/contact", label: t("nav.contact") },
    { href: "/dealer", label: t("nav.dealerPortal"), hard: true },
    ...(authConfigured ? [{ href: session ? "/account" : "/login", label: t("nav.account") }] : []),
  ];

  const submitSearch = (e: React.FormEvent) => {
    e.preventDefault();
    // The search itself (query text, result count, clicks) is recorded by the Shop page once results
    // load; here we only note that the header search was used.
    track("navigation_click", { surface: "nav_search" });
    navigate(query.trim() ? `/shop?q=${encodeURIComponent(query.trim())}` : "/shop");
    setSearchOpen(false);
  };

  return (
    <header ref={headerRef} className="nav nav--store is-solid" data-theme="dark">
      <AnnouncementBar {...announcementContent} />

      <div className="nav__bar">
        <a className="nav__logo" href="/" aria-label={`${BRAND} home`}>
          {BRAND}
        </a>

        <nav className="nav__links" aria-label="Primary">
          {navItems.map((item) => {
            const common = {
              "aria-current": currentPath === item.to ? ("page" as const) : undefined,
              onClick: () => track("navigation_click", { surface: navSurface(item.to), metadata: { target: item.to } }),
            };
            return isHard(item.to) ? (
              <a key={item.to + item.label} {...common} href={item.to}>
                {item.label}
              </a>
            ) : (
              <Link key={item.to + item.label} {...common} to={item.to}>
                {item.label}
              </Link>
            );
          })}
        </nav>

        <div className="nav__right">
          <button
            type="button"
            className="nav__icon"
            onClick={() => setSearchOpen((v) => !v)}
            aria-label={t("header.searchPlaceholder")}
            aria-expanded={searchOpen}
          >
            <Search size={19} />
          </button>
          <LanguageSwitcher light className="nav__hide-md" />
          {authConfigured && (
            <Link to={session ? "/account" : "/login"} aria-label={t("header.account")} className="nav__icon nav__hide-md">
              <User size={19} />
            </Link>
          )}
          <Link to="/shop?wishlist=1" aria-label={t("header.wishlist")} className="nav__icon">
            <Heart size={19} />
            {wishlist.length > 0 && <span className="nav__badge">{wishlist.length}</span>}
          </Link>
          <Link
            to="/cart"
            className="btn btn--outline cartbtn"
            aria-label={t("header.cart")}
            data-cart-target
            onClick={(e) => {
              track("navigation_click", { surface: "nav_cart" });
              if (isDrawerBreakpoint) {
                e.preventDefault();
                openCartDrawer();
              }
            }}
          >
            <ShoppingCart
              size={18}
              key={!isDrawerBreakpoint ? recentCartActivity?.id : undefined}
              className={clsx(!isDrawerBreakpoint && "animate-cartBounce motion-reduce:animate-none")}
            />
            <span>{t("header.cart")}</span>
            {cartCount > 0 && <b className="cartbtn__n">{cartCount}</b>}
            <MobileCartAddedIndicator />
          </Link>
          <PagesMenu
            items={menuItems}
            as={Link}
            label={t("nav.menu")}
            open={previewMobileMenuOpen}
            onNavigate={(it: { href: string }) => track("navigation_click", { surface: navSurface(it.href), metadata: { target: it.href } })}
            footer={<LanguageSwitcher light dropUp />}
          />
        </div>
      </div>

      {searchOpen && (
        <div className="nav__searchrow">
          <form onSubmit={submitSearch} role="search">
            <input
              autoFocus
              value={query}
              onChange={(e) => setQuery(e.target.value)}
              type="search"
              placeholder={t("header.searchPlaceholder")}
              aria-label={t("header.searchPlaceholder")}
            />
            <button type="submit">{t("header.search")}</button>
          </form>
        </div>
      )}
    </header>
  );
}

import { Outlet, useLocation } from "react-router-dom";
import { useEffect } from "react";
import { Header } from "./Header";
import { Footer } from "./Footer";
import { Toast } from "./Toast";
import { CartDrawer } from "./cart/CartDrawer";

export function Layout() {
  const { pathname } = useLocation();

  useEffect(() => {
    window.scrollTo(0, 0);
  }, [pathname]);

  return (
    <div className="min-h-screen flex flex-col">
      <Header />
      {/* The Delite nav is fixed, so the page starts below it (its height is published by Header). */}
      <main className="flex-1" style={{ paddingTop: "var(--header-height, 72px)" }}>
        {/* Keyed by pathname only, so filter/query changes on the same page don't replay the fade. */}
        <div key={pathname} className="page-in">
          <Outlet />
        </div>
      </main>
      <Footer />
      <Toast />
      <CartDrawer />
    </div>
  );
}

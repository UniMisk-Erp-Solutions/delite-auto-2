import React, { Suspense, lazy } from 'react';
import { createRoot } from 'react-dom/client';
import App from './App.jsx';
import './styles.css';
import './shop.css';
import './product/product.css';

// Pages (each is its own page load, so a visitor only pays for the one they open):
//   "/"           the landing page (scroll story with the 3D car)         - unchanged
//   "/product"    the 3D explorer                                          - unchanged
//   "/catalogue"  the original accessories catalogue (was "/shop")         - unchanged, new URL
//   everything else is the store: shop, product pages, cart, account, blog, admin ... (src/clone)
// The dealer portal is a separate entry (dealer.html, served at /dealer).
const ProductPage = lazy(() => import('./product/ProductPage.jsx'));
const CatalogPage = lazy(() => import('./shop/CatalogPage.jsx'));
const StoreApp = lazy(() => import('./clone/App.tsx'));
const path = window.location.pathname.replace(/\/+$/, '') || '/';

function Page() {
  if (path === '/') return <App />;
  if (path === '/product') return <ProductPage />;
  if (path === '/catalogue') return <CatalogPage />;
  return <StoreApp />;
}

createRoot(document.getElementById('root')).render(
  <React.StrictMode>
    {path === '/' ? (
      <App />
    ) : (
      <Suspense fallback={null}>
        <Page />
      </Suspense>
    )}
  </React.StrictMode>
);

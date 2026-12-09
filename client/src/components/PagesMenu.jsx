import { useEffect, useRef, useState } from 'react';
import '../navpages.css';

// The nav's "all pages" dropdown. Used by the landing nav (plain <a> links, full page loads) and by the
// store pages (router <Link>s). `items`: [{ href, label, hard? }] - `hard` links always do a full page
// load (the landing, the 3D explorer, the dealer portal live outside the store's router).
/**
 * @param {{ items: { href: string, label: string, hard?: boolean }[], label?: string, as?: any, open?: boolean,
 *   onToggle?: (open: boolean) => void, onNavigate?: (item: any) => void, footer?: any }} props
 */
export function PagesMenu({ items, label = 'Menu', as: LinkComp, open: controlled, onToggle, onNavigate, footer }) {
  const [inner, setInner] = useState(false);
  const open = controlled ?? inner;
  const ref = useRef(null);
  const setOpen = (v) => {
    setInner(v);
    onToggle?.(v);
  };

  useEffect(() => {
    if (!open) return undefined;
    const onDown = (e) => {
      if (!ref.current?.contains(e.target)) setOpen(false);
    };
    const onKey = (e) => e.key === 'Escape' && setOpen(false);
    document.addEventListener('mousedown', onDown);
    document.addEventListener('keydown', onKey);
    return () => {
      document.removeEventListener('mousedown', onDown);
      document.removeEventListener('keydown', onKey);
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open]);

  const here = typeof window !== 'undefined' ? window.location.pathname : '';

  return (
    <div className="nav__menu" ref={ref}>
      <button
        type="button"
        className="nav__icon"
        aria-label={label}
        aria-haspopup="true"
        aria-expanded={open}
        onClick={() => setOpen(!open)}
      >
        <svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" aria-hidden="true">
          {open ? <path d="M6 6l12 12M18 6L6 18" /> : <path d="M4 7h16M4 12h16M4 17h16" />}
        </svg>
      </button>
      {open && (
        <nav className="nav__panel" aria-label={label}>
          {items.map((it) => {
            const props = {
              'aria-current': here === it.href.split('?')[0] ? 'page' : undefined,
              onClick: () => {
                setOpen(false);
                onNavigate?.(it);
              },
            };
            return it.hard || !LinkComp ? (
              <a key={it.href} {...props} href={it.href}>
                {it.label}
              </a>
            ) : (
              <LinkComp key={it.href} {...props} to={it.href}>
                {it.label}
              </LinkComp>
            );
          })}
          {footer && <div className="nav__panel-foot">{footer}</div>}
        </nav>
      )}
    </div>
  );
}

import { useEffect, useState } from "react";
import { Link, useNavigate, useParams } from "react-router-dom";
import { ArrowLeft, Check, ChevronLeft, ChevronRight, Minus, Plus } from "lucide-react";
import { dealerApi, type CatalogProduct, type CatalogVariant, type ProductMediaItem } from "../lib/dealerApi";
import { templateIdFromSlug } from "../lib/slug";
import { ApiError } from "../lib/transport";
import { useMe } from "../DealerShell";
import { btnPrimary, EmptyState, ErrorState, inputClass, money, ProductThumb, Skeleton, Spinner, useApi } from "../ui";
import { ProductCard, REASONS, taxNote } from "./Catalog";

function priceAtQty(variant: CatalogVariant, qty: number): number | null {
  let price = variant.pricePaise;
  for (const t of variant.tiers) if (qty >= t.minQty) price = t.pricePaise;
  return price;
}

export function ProductDetail() {
  const { slug } = useParams();
  const id = templateIdFromSlug(slug);
  const { data, error, loading, reload } = useApi(() => (id ? dealerApi.product(id) : Promise.reject(new ApiError("NOT_FOUND", "Product not found"))), [id]);

  return (
    <div className="max-w-6xl">
      <Breadcrumbs product={data?.product} />
      {loading && <Skeleton className="h-96" />}
      {error && (
        error.code === "NOT_FOUND" ? (
          <EmptyState title="Product not found" action={<Link to="/catalog" className={btnPrimary}>Back to catalogue</Link>}>
            This product doesn't exist or isn't part of your catalogue.
          </EmptyState>
        ) : (
          <ErrorState error={error} onRetry={reload} />
        )
      )}
      {data && (
        <>
          <div className="grid lg:grid-cols-2 gap-8 lg:gap-10 mb-10 items-start">
            {/* `media`/`related` fall back to [] — keeps this page from breaking against an older
                deployed dealer-portal function that hasn't shipped these fields yet. */}
            <Gallery media={data.product.media ?? []} name={data.product.name} />
            <DetailPanel product={data.product} />
          </div>

          {data.product.description && (
            <section className="max-w-3xl mb-12 pt-8 border-t border-line">
              <h2 className="text-lg font-semibold mb-3">Description</h2>
              <p className="text-[14.5px] text-steel-700 leading-relaxed whitespace-pre-line">{data.product.description}</p>
            </section>
          )}

          {(data.related ?? []).length > 0 && (
            <section className="pt-8 border-t border-line">
              <h2 className="text-lg font-semibold mb-4">More products in your catalogue</h2>
              <div className="grid sm:grid-cols-2 lg:grid-cols-3 xl:grid-cols-4 gap-4">
                {data.related.map((p) => <ProductCard key={p.templateId} product={p} />)}
              </div>
            </section>
          )}
        </>
      )}
    </div>
  );
}

function Breadcrumbs({ product }: { product?: CatalogProduct }) {
  return (
    <nav aria-label="Breadcrumb" className="flex items-center gap-1.5 text-[12.5px] text-steel-500 mb-4 flex-wrap">
      <Link to="/catalog" className="hover:text-ink inline-flex items-center gap-1">
        <ArrowLeft className="w-3.5 h-3.5" aria-hidden /> My catalogue
      </Link>
      {product?.categories[0] && (
        <>
          <ChevronRight className="w-3 h-3" aria-hidden />
          <span>{product.categories[0]}</span>
        </>
      )}
      {product && (
        <>
          <ChevronRight className="w-3 h-3" aria-hidden />
          <span className="text-ink truncate max-w-[40ch]">{product.name}</span>
        </>
      )}
    </nav>
  );
}

/** Big selected image + clickable thumbnails + prev/next when there's more than one — falls back to
 * the shared initial-letter placeholder (never a broken image) when the gallery is empty or every
 * image fails to load. */
function Gallery({ media, name }: { media: ProductMediaItem[]; name: string }) {
  const [index, setIndex] = useState(0);
  const [failedIds, setFailedIds] = useState<Set<string>>(new Set());
  useEffect(() => {
    setIndex(0);
    setFailedIds(new Set());
  }, [media]);

  const usable = media.filter((m) => !failedIds.has(m.id));
  const markFailed = (id: string) => setFailedIds((prev) => new Set(prev).add(id));

  if (usable.length === 0) {
    return <ProductThumb url={null} name={name} className="w-full aspect-square" />;
  }

  const activeIndex = Math.min(index, usable.length - 1);
  const active = usable[activeIndex];

  return (
    <div className="min-w-0">
      <div className="relative w-full aspect-square rounded-lg border border-line bg-white overflow-hidden">
        <img
          key={active.id}
          src={active.url}
          alt={active.alt}
          className="w-full h-full object-contain"
          onError={() => markFailed(active.id)}
        />
        {usable.length > 1 && (
          <>
            <button
              type="button"
              aria-label="Previous image"
              onClick={() => setIndex((i) => (i - 1 + usable.length) % usable.length)}
              className="absolute left-2 top-1/2 -translate-y-1/2 grid place-items-center w-8 h-8 rounded-full bg-white/90 border border-line hover:bg-white"
            >
              <ChevronLeft className="w-4 h-4" />
            </button>
            <button
              type="button"
              aria-label="Next image"
              onClick={() => setIndex((i) => (i + 1) % usable.length)}
              className="absolute right-2 top-1/2 -translate-y-1/2 grid place-items-center w-8 h-8 rounded-full bg-white/90 border border-line hover:bg-white"
            >
              <ChevronRight className="w-4 h-4" />
            </button>
          </>
        )}
      </div>
      {usable.length > 1 && (
        <div className="flex gap-2 mt-3 flex-wrap" role="tablist" aria-label="Product images">
          {usable.map((m, i) => (
            <button
              key={m.id}
              type="button"
              role="tab"
              aria-selected={i === activeIndex}
              aria-label={`Image ${i + 1} of ${usable.length}`}
              onClick={() => setIndex(i)}
              className={`w-16 h-16 rounded-md border overflow-hidden shrink-0 ${i === activeIndex ? "border-ink ring-1 ring-ink" : "border-line hover:border-steel-400"}`}
            >
              <img src={m.url} alt={m.alt} className="w-full h-full object-contain bg-white" onError={() => markFailed(m.id)} />
            </button>
          ))}
        </div>
      )}
    </div>
  );
}

/** Name, category, dealer price (+ tax basis), a variant selector when there's more than one
 * variant, a quantity stepper and Add to cart — no "Buy Now" and no public ratings, which don't
 * exist in the dealer engine. */
function DetailPanel({ product }: { product: CatalogProduct }) {
  const { setCartLines } = useMe();
  const navigate = useNavigate();
  const variants = product.variants;

  const [variantId, setVariantId] = useState<number | undefined>(variants.length === 1 ? variants[0].variantId : undefined);
  useEffect(() => {
    setVariantId(variants.length === 1 ? variants[0].variantId : undefined);
  }, [product.templateId]);

  const selected = variants.find((v) => v.variantId === variantId);
  const [qty, setQty] = useState(selected?.minQty ?? 1);
  useEffect(() => {
    setQty(selected?.minQty ?? 1);
  }, [variantId]);
  const [busy, setBusy] = useState(false);
  const [msg, setMsg] = useState<{ ok: boolean; text: string } | null>(null);

  const step = selected?.qtyMultiple ?? 1;
  const unit = selected ? priceAtQty(selected, qty) : null;

  const add = async () => {
    if (!selected) return;
    setBusy(true);
    setMsg(null);
    try {
      const { quote } = await dealerApi.cart();
      const existing = quote.lines.find((l) => l.variantId === selected.variantId)?.quantity ?? 0;
      const res = await dealerApi.setItem(selected.variantId, existing + qty);
      setCartLines(res.quote.lines.length);
      setMsg({ ok: true, text: `Added — ${existing + qty} in your cart` });
    } catch (err) {
      setMsg({ ok: false, text: err instanceof ApiError ? err.message : "Couldn't add to cart" });
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="flex flex-col min-w-0">
      {product.categories[0] && (
        <div className="font-mono text-[11px] uppercase tracking-widest text-steel-500 mb-1.5">{product.categories[0]}</div>
      )}
      <h1 className="text-2xl font-semibold leading-tight mb-1">{product.name}</h1>
      {product.sku && <p className="text-[12.5px] text-steel-500">SKU {product.sku}</p>}

      <div className="mt-4 pt-4 border-t border-line">
        {unit !== null ? (
          <div className="price font-semibold text-[22px]">
            {money(unit)} <span className="font-sans text-[12px] font-normal text-steel-500">{taxNote(selected?.taxBasis ?? null)}</span>
          </div>
        ) : variants.length > 1 && !selected ? (
          <div className="text-[13px] text-steel-500">Select an option to see your price</div>
        ) : (
          <div className="text-[13px] text-steel-500">{REASONS.no_price}</div>
        )}
        {selected?.publicPricePaise != null && (
          <div className="text-[11.5px] text-steel-500 mt-1">Reference: <s>{money(selected.publicPricePaise)}</s></div>
        )}
        {selected && selected.tiers.length > 1 && <div className="text-[12px] text-emerald-700 mt-1">Volume pricing available</div>}
      </div>

      {variants.length > 1 && (
        <div className="mt-4 pt-4 border-t border-line">
          <label htmlFor="variant-select" className="text-[13px] font-semibold mb-2 block">Select an option</label>
          <select
            id="variant-select"
            value={variantId ?? ""}
            onChange={(e) => setVariantId(e.target.value ? Number(e.target.value) : undefined)}
            className={inputClass}
          >
            <option value="" disabled>Choose an option</option>
            {variants.map((v) => (
              <option key={v.variantId} value={v.variantId} disabled={!v.orderable}>
                {v.attributes.length ? v.attributes.map((a) => `${a.attribute}: ${a.value}`).join(", ") : v.name}
                {!v.orderable ? ` (${REASONS[v.unavailableReason ?? "unavailable"]})` : ""}
              </option>
            ))}
          </select>
          {!selected && <p className="text-[12px] text-sale mt-1.5">Choose an option to continue</p>}
        </div>
      )}

      {selected && selected.tiers.length > 1 && (
        <table className="mt-4 text-[12.5px] w-full max-w-xs">
          <caption className="sr-only">Volume pricing</caption>
          <thead><tr className="text-left text-steel-500"><th className="font-medium pr-4">Quantity</th><th className="font-medium">Price each</th></tr></thead>
          <tbody>
            {selected.tiers.map((t, i) => (
              <tr key={t.minQty} className={priceAtQty(selected, qty) === t.pricePaise ? "font-semibold" : ""}>
                <td className="pr-4">{t.minQty}{selected.tiers[i + 1] ? `–${selected.tiers[i + 1].minQty - 1}` : "+"}</td>
                <td className="price">{money(t.pricePaise)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      )}

      {selected?.orderable && (
        <div className="mt-5 pt-5 border-t border-line flex flex-wrap items-center gap-3">
          <div className="inline-flex items-center border border-line rounded-md" role="group" aria-label="Quantity">
            <button type="button" className="w-9 h-10 grid place-items-center disabled:opacity-40" aria-label="Decrease quantity" disabled={qty - step < selected.minQty} onClick={() => setQty((q) => q - step)}><Minus className="w-4 h-4" /></button>
            <span className="w-14 text-center text-[14px] font-medium tabular-nums" aria-live="polite">{qty}</span>
            <button type="button" className="w-9 h-10 grid place-items-center" aria-label="Increase quantity" onClick={() => setQty((q) => q + step)}><Plus className="w-4 h-4" /></button>
          </div>
          <button type="button" onClick={add} disabled={busy} className={btnPrimary}>{busy ? <Spinner /> : null} Add to cart</button>
          {msg?.ok && <button type="button" onClick={() => navigate("/cart")} className="text-[13px] underline inline-flex items-center gap-1"><Check className="w-4 h-4" aria-hidden /> View cart</button>}
        </div>
      )}
      {selected?.orderable && (selected.minQty > 1 || step > 1) && (
        <p className="text-[12px] text-steel-500 mt-1.5">Min {selected.minQty}{step > 1 ? `, in packs of ${step}` : ""}</p>
      )}

      {variants.length === 1 && !variants[0].orderable && (
        <p className="mt-5 pt-5 border-t border-line text-[12.5px] text-amber-700">{REASONS[variants[0].unavailableReason ?? "unavailable"]}</p>
      )}

      {msg && <p role={msg.ok ? "status" : "alert"} className={`mt-2 text-[12.5px] ${msg.ok ? "text-emerald-700" : "text-sale"}`}>{msg.text}</p>}
    </div>
  );
}

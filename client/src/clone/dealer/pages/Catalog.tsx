import { useEffect, useState, type FormEvent } from "react";
import { Link, useSearchParams } from "react-router-dom";
import { Search } from "lucide-react";
import { dealerApi, type CatalogProduct } from "../lib/dealerApi";
import { productPath } from "../lib/slug";
import { btnOutline, EmptyState, ErrorState, inputClass, money, ProductThumb, Skeleton, useApi } from "../ui";

export const taxNote = (basis: "exclusive" | "inclusive" | null) => (basis === "inclusive" ? "incl. tax" : "excl. tax");

export const REASONS: Record<string, string> = {
  no_price: "Pricing pending — not orderable yet",
  unavailable: "Currently unavailable",
  out_of_stock: "Out of stock",
  not_orderable: "Not orderable right now",
};

export function Catalog() {
  const [params, setParams] = useSearchParams();
  const q = params.get("q") ?? "";
  const page = Math.max(1, Number(params.get("page")) || 1);
  const categoryId = Number(params.get("category")) || undefined;
  const [draft, setDraft] = useState(q);
  useEffect(() => setDraft(q), [q]);
  const { data, error, loading, reload } = useApi(() => dealerApi.catalog({ q: q || undefined, page, pageSize: 12, categoryId }), [q, page, categoryId]);
  const cats = useApi(() => dealerApi.categories(), []);

  const update = (next: Record<string, string | undefined>) => {
    const out = new URLSearchParams(params);
    for (const [k, v] of Object.entries(next)) {
      if (v) out.set(k, v);
      else out.delete(k);
    }
    setParams(out);
  };
  const submit = (e: FormEvent) => {
    e.preventDefault();
    update({ q: draft.trim() || undefined, page: undefined });
  };
  const goPage = (p: number) => {
    update({ page: String(p) });
    window.scrollTo({ top: 0 });
  };
  const categories = cats.data?.categories ?? [];
  const activeCategory = categories.find((c) => c.id === categoryId);

  return (
    <div className="max-w-6xl">
      <div className="flex flex-wrap items-end justify-between gap-4 mb-4">
        <div>
          <h1 className="text-2xl font-semibold">My catalogue</h1>
          <p className="text-[13.5px] text-steel-500" aria-live="polite">{data ? `${data.total} product${data.total === 1 ? "" : "s"}${activeCategory ? ` in ${activeCategory.name}` : ""}${q ? ` matching “${q}”` : ""}` : "Loading…"}</p>
        </div>
        <form onSubmit={submit} role="search" className="flex gap-2 w-full sm:w-auto">
          <label htmlFor="cat-q" className="sr-only">Search products or SKU</label>
          <input id="cat-q" value={draft} onChange={(e) => setDraft(e.target.value)} placeholder="Search products or SKU" className={`${inputClass} sm:w-72`} />
          <button type="submit" className={btnOutline} aria-label="Search"><Search className="w-4 h-4" /></button>
        </form>
      </div>

      {categories.length > 1 && (
        <nav aria-label="Categories" className="flex flex-wrap gap-2 mb-5">
          <button type="button" aria-pressed={!categoryId} onClick={() => update({ category: undefined, page: undefined })} className={`px-3.5 h-9 rounded-full text-[13px] border ${!categoryId ? "bg-ink text-white border-ink" : "bg-white border-line hover:bg-steel-50"}`}>All</button>
          {categories.map((c) => (
            <button key={c.id} type="button" aria-pressed={c.id === categoryId} onClick={() => update({ category: String(c.id), page: undefined })} className={`px-3.5 h-9 rounded-full text-[13px] border ${c.id === categoryId ? "bg-ink text-white border-ink" : "bg-white border-line hover:bg-steel-50"}`}>
              {c.name} <span className="opacity-60">({c.count})</span>
            </button>
          ))}
        </nav>
      )}

      {error && <ErrorState error={error} onRetry={reload} />}
      {loading && !error && (
        <div className="grid sm:grid-cols-2 lg:grid-cols-3 xl:grid-cols-4 gap-4" role="status" aria-label="Loading products">
          {Array.from({ length: 8 }).map((_, i) => <Skeleton key={i} className="h-64" />)}
        </div>
      )}
      {!loading && !error && data && data.items.length === 0 && (
        q || categoryId ? (
          <EmptyState title="No results" action={<button type="button" className={btnOutline} onClick={() => update({ q: undefined, category: undefined, page: undefined })}>Clear filters</button>}>Nothing in your catalogue matches{q ? ` “${q}”` : " that category"}.</EmptyState>
        ) : (
          <EmptyState title="No products assigned yet">Delite hasn't opened any products for your account yet. Please contact your representative.</EmptyState>
        )
      )}
      {!loading && !error && data && data.items.length > 0 && (
        <>
          <div className="grid sm:grid-cols-2 lg:grid-cols-3 xl:grid-cols-4 gap-4">
            {data.items.map((p) => <ProductCard key={p.templateId} product={p} />)}
          </div>
          {data.totalPages > 1 && (
            <nav aria-label="Pagination" className="flex items-center justify-between mt-6 text-[13px]">
              <span className="text-steel-500">Page {data.page} of {data.totalPages}</span>
              <div className="flex gap-2">
                <button type="button" className={btnOutline} disabled={data.page <= 1} onClick={() => goPage(data.page - 1)}>Previous</button>
                <button type="button" className={btnOutline} disabled={data.page >= data.totalPages} onClick={() => goPage(data.page + 1)}>Next</button>
              </div>
            </nav>
          )}
        </>
      )}
    </div>
  );
}

export function ProductCard({ product }: { product: CatalogProduct }) {
  const orderable = product.variants.some((v) => v.orderable);
  const basis = product.variants.find((v) => v.pricePaise !== null)?.taxBasis ?? null;
  const hasTiers = product.variants.some((v) => v.tiers.length > 1);
  const reason = product.variants.find((v) => !v.orderable)?.unavailableReason;
  return (
    <Link to={productPath(product)} className="card-surface rounded-lg p-4 flex flex-col gap-3 hover:shadow-lift transition-shadow">
      <ProductThumb url={product.imageUrl} name={product.name} className="w-full h-36" />
      <div>
        <div className="text-[14px] font-medium leading-snug line-clamp-2">{product.name}</div>
        <div className="text-[12px] text-steel-500 mt-0.5">{product.sku ? `SKU ${product.sku}` : product.categories[0]}{product.variants.length > 1 ? ` · ${product.variants.length} variants` : ""}</div>
      </div>
      <div className="mt-auto">
        {product.fromPricePaise !== null ? (
          <div className="price font-semibold text-[16px]">
            {product.variants.length > 1 ? <span className="text-[12px] font-normal text-steel-500">From </span> : null}
            {money(product.fromPricePaise)} <span className="font-sans text-[11.5px] font-normal text-steel-500">{taxNote(basis)}</span>
          </div>
        ) : (
          <div className="text-[12.5px] text-steel-500">{REASONS.no_price}</div>
        )}
        {hasTiers && <div className="text-[12px] text-emerald-700 mt-1">Volume pricing available</div>}
        {!orderable && product.fromPricePaise !== null && <div className="text-[12px] text-amber-700 mt-1">{REASONS[reason ?? "unavailable"]}</div>}
      </div>
    </Link>
  );
}

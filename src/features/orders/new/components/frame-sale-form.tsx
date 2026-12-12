"use client";

import { Check, Loader2, Minus, Plus, ShoppingBag } from "lucide-react";
import { useLocale, useTranslations } from "next-intl";
import { useState, type ReactNode } from "react";
import { toast } from "sonner";
import { ChoiceChips } from "@/components/shared/choice-chips";
import { MoneyInput } from "@/components/shared/money-input";
import { PageHeader } from "@/components/shared/page";
import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
import { Label } from "@/components/ui/label";
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from "@/components/ui/select";
import { Link } from "@/i18n/navigation";
import { localized } from "@/lib/localized";
import { useFormat } from "@/lib/use-format";
import { cn } from "@/lib/utils";
import { createFrameSale } from "../actions";
import type { NewOrderData } from "../data";

interface Sold {
  orderId: string;
  displayNumber: string;
  storeName: string;
  total: number;
}

/**
 * « Monture seule » (SPEC §8): a frame (+ accessories / lenses in stock) sold over the counter.
 * No client, no slip number, no prescription; paid in full and delivered when recorded
 * (create_frame_sale). The total starts at the items' price and may go up, never below.
 */
export function FrameSaleForm({ data, modeSwitch }: { data: NewOrderData; modeSwitch?: ReactNode }) {
  const t = useTranslations("frameSale");
  const tw = useTranslations("wizard");
  const te = useTranslations("errors");
  const locale = useLocale();
  const f = useFormat();
  const [storeId, setStoreId] = useState(data.defaultStoreId);
  const [frameId, setFrameId] = useState<string | undefined>();
  const [items, setItems] = useState<Record<string, number>>({});
  const [typedTotal, setTypedTotal] = useState<number | undefined>();
  const [methodId, setMethodId] = useState(data.paymentMethods[0]?.id ?? "");
  const [submitted, setSubmitted] = useState(false);
  const [pending, setPending] = useState(false);
  const [sold, setSold] = useState<Sold | null>(null);

  const frameTypes = new Set(data.productTypes.filter((ty) => ty.is_frame).map((ty) => ty.id));
  const frames = data.categories.filter((c) => frameTypes.has(c.typeId));
  const otherTypes = data.productTypes.filter((ty) => !ty.is_frame && data.categories.some((c) => c.typeId === ty.id));
  const stockOf = (categoryId: string) => data.stock[`${storeId}:${categoryId}`] ?? 0;
  const priceOf = (categoryId: string) => data.categories.find((c) => c.id === categoryId)?.salePrice ?? 0;
  const itemsPrice = Math.round(((frameId ? priceOf(frameId) : 0) + Object.entries(items).reduce((s, [id, q]) => s + priceOf(id) * q, 0)) * 100) / 100;
  // The total follows the items until the secretary types another amount.
  const total = typedTotal ?? itemsPrice;
  const store = data.stores.find((s) => s.id === storeId);

  const errors = {
    frame: !frameId ? t("frameRequired") : null,
    total: total < itemsPrice ? tw("totalBelowItems", { amount: itemsPrice }) : null,
    method: !methodId ? tw("methodRequired") : null,
  };
  const hasErrors = Object.values(errors).some(Boolean);

  const reset = (keepStore = true) => {
    setFrameId(undefined);
    setItems({});
    setTypedTotal(undefined);
    setSubmitted(false);
    if (!keepStore) setStoreId(data.defaultStoreId);
  };

  const submit = async () => {
    setSubmitted(true);
    if (hasErrors || !frameId) {
      toast.error(tw("fixErrors"));
      return;
    }
    setPending(true);
    const result = await createFrameSale({
      store_id: storeId,
      items: [{ category_id: frameId, qty: 1 }, ...Object.entries(items).filter(([, q]) => q > 0).map(([category_id, qty]) => ({ category_id, qty }))],
      total,
      method_id: methodId,
    });
    setPending(false);
    if (!result.ok) {
      toast.error(te(result.error));
      return;
    }
    setSold({ ...result.data, storeName: store?.name ?? "", total });
  };

  if (sold) {
    return (
      <div className="mx-auto flex max-w-lg flex-col items-center py-10 text-center sm:py-16" role="status" aria-live="polite" data-testid="frame-sale-created">
        <span className="grid size-24 place-items-center rounded-full bg-success/12 text-success">
          <ShoppingBag className="size-10" aria-hidden="true" />
        </span>
        <h1 className="mt-6 text-2xl font-semibold">{t("successTitle")}</h1>
        <p className="num mt-3 text-3xl font-bold tracking-tight text-primary sm:text-4xl">{tw("successNumber", { number: sold.displayNumber, location: sold.storeName })}</p>
        <p className="mt-3 text-muted-foreground">{t("successBody", { total: f.money(sold.total) })}</p>
        <div className="mt-8 flex w-full flex-col gap-3 sm:flex-row sm:justify-center">
          <Button
            size="lg"
            onClick={() => {
              setSold(null);
              reset();
            }}
          >
            <Plus />
            {t("another")}
          </Button>
          <Button asChild size="lg" variant="outline">
            <Link href={`/orders/${sold.orderId}`}>{t("view")}</Link>
          </Button>
        </div>
      </div>
    );
  }

  return (
    <>
      <PageHeader title={tw("title")} description={t("description")} />
      {modeSwitch}
      <form
        onSubmit={(e) => {
          e.preventDefault();
          void submit();
        }}
        noValidate
        className="grid grid-cols-1 gap-6 pb-24 md:pb-0 lg:grid-cols-[minmax(0,1fr)_340px] xl:grid-cols-[minmax(0,1fr)_380px]"
      >
        <Card className="min-w-0">
          <CardContent className="space-y-8 py-1">
            {data.stores.length > 1 ? (
              <div className="space-y-2">
                <Label htmlFor="sale-store">{tw("location")}</Label>
                <Select
                  value={storeId}
                  onValueChange={(v) => {
                    setStoreId(v);
                    reset();
                  }}
                >
                  <SelectTrigger id="sale-store" className="w-full sm:w-80">
                    <SelectValue />
                  </SelectTrigger>
                  <SelectContent>
                    {data.stores.map((s) => (
                      <SelectItem key={s.id} value={s.id}>
                        {s.name}
                      </SelectItem>
                    ))}
                  </SelectContent>
                </Select>
              </div>
            ) : (
              <p className="text-sm text-muted-foreground">{t("storeFixed", { store: store?.name ?? "—" })}</p>
            )}

            <section className="space-y-3">
              <h2 className="text-base font-semibold">{tw("frame")}</h2>
              {frames.length === 0 ? (
                <p className="text-sm text-muted-foreground">{t("noFrames")}</p>
              ) : (
                <ul className="grid grid-cols-1 gap-3 sm:grid-cols-2 xl:grid-cols-3" role="radiogroup" aria-label={tw("frame")}>
                  {frames.map((c) => {
                    const stock = stockOf(c.id);
                    const selected = frameId === c.id;
                    return (
                      <li key={c.id}>
                        <button
                          type="button"
                          role="radio"
                          aria-checked={selected}
                          disabled={stock <= 0}
                          data-testid={`sale-frame-${c.name}`}
                          onClick={() => setFrameId(selected ? undefined : c.id)}
                          className={cn(
                            "relative flex w-full flex-col items-start gap-1 rounded-2xl border p-4 text-left transition-all",
                            selected ? "border-primary bg-primary/5 ring-2 ring-primary" : "hover:border-primary/40",
                            stock <= 0 && "cursor-not-allowed opacity-50",
                          )}
                        >
                          {selected && (
                            <span className="absolute top-3 right-3 grid size-6 place-items-center rounded-full bg-primary text-primary-foreground">
                              <Check className="size-4" aria-hidden="true" />
                            </span>
                          )}
                          <span className="font-semibold">{c.name}</span>
                          <span className="num text-lg font-bold">{f.money(c.salePrice)}</span>
                          <span className={cn("num text-xs", stock <= 0 ? "text-destructive" : "text-muted-foreground")}>
                            {stock <= 0 ? tw("outOfStock") : tw("inStock", { count: stock })}
                          </span>
                        </button>
                      </li>
                    );
                  })}
                </ul>
              )}
              {submitted && errors.frame && <p className="text-sm text-destructive">{errors.frame}</p>}
            </section>

            {otherTypes.map((ty) => (
              <section key={ty.id} className="space-y-3">
                <h2 className="text-base font-semibold">
                  {localized(ty, locale)} <span className="text-sm font-normal text-muted-foreground">{t("optional")}</span>
                </h2>
                <ul className="divide-y rounded-2xl border">
                  {data.categories
                    .filter((c) => c.typeId === ty.id)
                    .map((c) => {
                      const stock = stockOf(c.id);
                      const qty = items[c.id] ?? 0;
                      const set = (n: number) => setItems((cur) => ({ ...cur, [c.id]: Math.max(0, Math.min(stock, n)) }));
                      return (
                        <li key={c.id} className={cn("flex items-center gap-3 p-3", stock <= 0 && qty === 0 && "opacity-60")}>
                          <span className="min-w-0 flex-1">
                            <span className="block font-medium">{c.name}</span>
                            <span className="num text-xs text-muted-foreground">
                              {f.money(c.salePrice)} · {stock <= 0 ? tw("outOfStock") : tw("inStock", { count: stock })}
                            </span>
                          </span>
                          <div className="flex items-center gap-1">
                            <Button type="button" variant="outline" size="icon-sm" disabled={qty <= 0} onClick={() => set(qty - 1)} aria-label={tw("qtyLess", { name: c.name })}>
                              <Minus />
                            </Button>
                            <span className="num w-8 text-center font-semibold">{qty}</span>
                            <Button type="button" variant="outline" size="icon-sm" disabled={qty >= stock} onClick={() => set(qty + 1)} aria-label={tw("qtyMore", { name: c.name })}>
                              <Plus />
                            </Button>
                          </div>
                        </li>
                      );
                    })}
                </ul>
              </section>
            ))}
          </CardContent>
        </Card>

        <aside>
          <Card className="lg:sticky lg:top-24">
            <CardContent className="space-y-5">
              <h2 className="text-base font-semibold">{t("payment")}</h2>
              <div className="space-y-2">
                <Label htmlFor="sale-total">{tw("total")}</Label>
                <MoneyInput
                  id="sale-total"
                  size="lg"
                  value={total}
                  onChange={(n) => setTypedTotal(n)}
                  invalid={submitted && !!errors.total}
                  aria-describedby="sale-total-msg"
                />
                <p id="sale-total-msg" className={cn("text-sm", submitted && errors.total ? "text-destructive" : "text-muted-foreground")}>
                  {submitted && errors.total ? errors.total : t("totalHint", { amount: f.money(itemsPrice) })}
                </p>
              </div>
              <div className="space-y-2">
                <Label>{tw("paymentMethod")}</Label>
                <ChoiceChips label={tw("paymentMethod")} value={methodId} onChange={setMethodId} options={data.paymentMethods.map((m) => ({ value: m.id, label: localized(m, locale) }))} />
                {submitted && errors.method && <p className="text-sm text-destructive">{errors.method}</p>}
              </div>
              <p className="rounded-xl bg-muted px-3 py-2 text-sm text-muted-foreground">{t("paidInFull")}</p>
              <Button type="submit" size="lg" className="w-full" variant="attention" disabled={pending} data-testid="frame-sale-submit">
                {pending && <Loader2 className="animate-spin" />}
                {pending ? tw("validating") : t("submit", { total: f.money(total) })}
              </Button>
            </CardContent>
          </Card>
        </aside>
      </form>
    </>
  );
}

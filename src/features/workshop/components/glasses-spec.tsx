import { AlertTriangle, Clock, Timer } from "lucide-react";
import { useLocale, useTranslations } from "next-intl";
import { prescriptionLine } from "@/features/orders/lib/prescription";
import { localized } from "@/lib/localized";
import { cn } from "@/lib/utils";
import { daysSince, isLate, progress, type StuckDays, type Timed } from "../lib";
import type { GlassesSpec } from "../queries";

const BAR = { ok: "bg-success", soon: "bg-attention", late: "bg-destructive" } as const;
const TEXT = { ok: "text-success-text", soon: "text-attention-text", late: "text-destructive" } as const;

/** What to make: prescription, measures, lenses, treatments, frame. No client, no money. */
export function GlassesSpecSheet({ order: o }: { order: GlassesSpec }) {
  const t = useTranslations();
  const locale = useLocale();
  const measures = [
    o.epRe !== null && o.epLe !== null ? t("workshop.ep", { re: o.epRe, le: o.epLe }) : null,
    o.fittingHeight !== null ? t("workshop.height", { value: o.fittingHeight }) : null,
  ].filter(Boolean);

  return (
    <>
      <div className="space-y-0.5 rounded-xl bg-muted/60 px-3 py-2 text-sm">
        <p className="num">
          <span className="mr-2 font-bold">{t("rx.od")}</span>
          {prescriptionLine(o.rx.od)}
        </p>
        <p className="num">
          <span className="mr-2 font-bold">{t("rx.og")}</span>
          {prescriptionLine(o.rx.og)}
        </p>
        {measures.length > 0 && <p className="num pt-0.5 text-xs text-muted-foreground">{measures.join(" · ")}</p>}
      </div>

      <dl className="space-y-1.5 text-sm">
        <div className="flex gap-2">
          <dt className="w-16 shrink-0 text-muted-foreground">{t("workshop.lens")}</dt>
          <dd className="min-w-0 space-y-1">
            <span className={cn("block font-medium", !o.lensType && "text-muted-foreground")}>{o.lensType ? localized(o.lensType, locale) : t("workshop.noLensType")}</span>
            {o.treatments.length > 0 && (
              <span className="flex flex-wrap gap-1">
                {o.treatments.map((tr) => (
                  <span key={tr.label_fr} className="rounded-md bg-accent px-1.5 py-0.5 text-xs font-medium text-accent-foreground">
                    {localized(tr, locale)}
                  </span>
                ))}
              </span>
            )}
            {o.lensDetails && <span className="block text-xs whitespace-pre-line text-muted-foreground">{o.lensDetails}</span>}
          </dd>
        </div>
        <div className="flex gap-2">
          <dt className="w-16 shrink-0 text-muted-foreground">{t("workshop.frame")}</dt>
          <dd className="min-w-0 truncate font-medium">{o.ownFrame ? t("detail.clientFrame") : (o.frameName ?? "—")}</dd>
        </div>
      </dl>
    </>
  );
}

/** Days in the current step against the allowed days, and the age of the order. */
export function StepProgress({ order: o, stuckDays, now }: { order: Timed; stuckDays: StuckDays; now: Date }) {
  const t = useTranslations();
  const late = isLate(o, stuckDays, now);
  const bar = progress(o, stuckDays, now);
  return (
    <div className="mt-auto space-y-1.5">
      <div className="flex items-center justify-between gap-2 text-xs">
        <span className={cn("flex items-center gap-1 font-medium", TEXT[bar.tone])}>
          {late ? <AlertTriangle className="size-3.5" aria-hidden="true" /> : <Timer className="size-3.5" aria-hidden="true" />}
          {t("orders.daysInStatus", { count: daysSince(o.statusSince, now) })}
          {late && <span className="rounded bg-destructive/10 px-1.5 py-0.5 font-semibold">{t("workshop.late")}</span>}
        </span>
        <span className="flex items-center gap-1 text-muted-foreground">
          <Clock className="size-3.5" aria-hidden="true" />
          {t("workshop.age", { count: daysSince(o.createdAt, now) })}
        </span>
      </div>
      <div className="h-1.5 overflow-hidden rounded-full bg-muted" aria-hidden="true">
        <div className={cn("h-full rounded-full transition-all", BAR[bar.tone])} style={{ width: `${Math.round(bar.ratio * 100)}%` }} />
      </div>
    </div>
  );
}

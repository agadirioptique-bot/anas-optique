"use client";

import { CheckCircle2, Loader2, Send, Truck } from "lucide-react";
import { useNow, useTranslations } from "next-intl";
import { useEffect, useState } from "react";
import { toast } from "sonner";
import { ChoiceChips } from "@/components/shared/choice-chips";
import { EmptyState, PageHeader } from "@/components/shared/page";
import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
import { useRouter } from "@/i18n/navigation";
import { useFormat } from "@/lib/use-format";
import { cn } from "@/lib/utils";
import { sendLabOrder } from "../actions";
import { isLate, splitLabOrders, type StuckDays } from "../lib";
import type { LabOrder } from "../queries";
import { GlassesSpecSheet, StepProgress } from "./glasses-spec";

type Tab = "todo" | "sent";

/**
 * Realtime refreshes the list when an order arrives (NotificationsProvider). This catches what it can miss
 * on a page left open all day: computer asleep, connection lost, the first seconds after opening.
 */
function useKeepFresh() {
  const router = useRouter();
  useEffect(() => {
    const refresh = () => {
      if (document.visibilityState === "visible") router.refresh();
    };
    const timer = setInterval(refresh, 60_000);
    document.addEventListener("visibilitychange", refresh);
    return () => {
      clearInterval(timer);
      document.removeEventListener("visibilitychange", refresh);
    };
  }, [router]);
}

/** The lab account's page (SPEC §8): pairs to make, then pairs sent back to their store. No client, no money. */
export function LabPage({ orders, stuckDays }: { orders: LabOrder[]; stuckDays: StuckDays }) {
  const t = useTranslations();
  const now = useNow({ updateInterval: 60_000 });
  const [tab, setTab] = useState<Tab>("todo");
  useKeepFresh();
  const { todo, sent } = splitLabOrders(orders);
  const shown = tab === "todo" ? todo : sent;

  return (
    <>
      <PageHeader title={t("workshop.lab.title")} description={t(tab === "todo" ? "workshop.lab.description" : "workshop.lab.sentHint")} />
      <ChoiceChips
        label={t("workshop.lab.tabs")}
        className="mb-5"
        value={tab}
        onChange={(v) => setTab((v || "todo") as Tab)}
        options={[
          { value: "todo", label: `${t("workshop.lab.todo")} · ${todo.length}` },
          { value: "sent", label: `${t("workshop.lab.sent")} · ${sent.length}` },
        ]}
      />
      {shown.length === 0 ? (
        <EmptyState
          illustration="box"
          title={t(tab === "todo" ? "workshop.lab.emptyTodo" : "workshop.lab.emptySent")}
          body={tab === "todo" ? t("workshop.lab.emptyTodoBody") : undefined}
        />
      ) : (
        <ul className="grid grid-cols-1 gap-4 md:grid-cols-2 xl:grid-cols-3">
          {shown.map((o) => (
            <li key={o.id} className="min-w-0">
              <LabCard order={o} stuckDays={stuckDays} now={now} />
            </li>
          ))}
        </ul>
      )}
    </>
  );
}

function LabCard({ order: o, stuckDays, now }: { order: LabOrder; stuckDays: StuckDays; now: Date }) {
  const t = useTranslations();
  const f = useFormat();
  const router = useRouter();
  const [sending, setSending] = useState(false);
  const todo = o.status === "in_workshop";
  const received = o.status === "in_store" || o.status === "delivered";

  const send = async () => {
    setSending(true);
    const result = await sendLabOrder({ orderId: o.id });
    setSending(false);
    if (result.ok) toast.success(t("workshop.lab.sentToast", { number: o.displayNumber, store: o.storeName }), { description: t("workshop.lab.sentToastBody") });
    else toast.error(t(`errors.${result.error}`));
    router.refresh();
  };

  return (
    <Card className={cn("h-full gap-3 py-4", todo && isLate(o, stuckDays, now) && "border-destructive/60")} data-testid={`lab-card-${o.displayNumber}`}>
      <CardContent className="flex h-full flex-col gap-3 px-4">
        <div className="flex min-w-0 items-center justify-between gap-2">
          <p className="num text-lg font-bold whitespace-nowrap">{o.displayNumber}</p>
          <p className="truncate rounded-md bg-muted px-2 py-0.5 text-sm font-medium text-muted-foreground">{o.storeName}</p>
        </div>
        <GlassesSpecSheet order={o} />
        {todo ? (
          <>
            <StepProgress order={o} stuckDays={stuckDays} now={now} />
            <Button size="lg" className="h-auto min-h-12 w-full justify-between py-2 text-left text-base whitespace-normal" disabled={sending} onClick={() => void send()} data-testid="lab-send">
              {t("workshop.lab.send", { store: o.storeName })}
              {sending ? <Loader2 className="size-5 animate-spin" aria-hidden="true" /> : <Send className="size-5" aria-hidden="true" />}
            </Button>
          </>
        ) : (
          <div className="mt-auto flex flex-wrap items-center justify-between gap-2 border-t pt-3 text-sm">
            <span className="text-muted-foreground">{t("workshop.lab.sentAt", { date: f.dateTime(o.sentAt) })}</span>
            <span className={cn("flex items-center gap-1.5 font-medium", received ? "text-success-text" : "text-attention-text")}>
              {received ? <CheckCircle2 className="size-4" aria-hidden="true" /> : <Truck className="size-4" aria-hidden="true" />}
              {t(received ? "workshop.lab.received" : "workshop.lab.waiting")}
            </span>
          </div>
        )}
      </CardContent>
    </Card>
  );
}

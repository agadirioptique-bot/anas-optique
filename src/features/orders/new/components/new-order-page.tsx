"use client";

import { useTranslations } from "next-intl";
import { useState } from "react";
import { ChoiceChips } from "@/components/shared/choice-chips";
import { usePathname, useRouter } from "@/i18n/navigation";
import type { NewOrderData } from "../data";
import { FrameSaleForm } from "./frame-sale-form";
import { NewOrderWizard } from "./new-order-wizard";

export type NewOrderMode = "glasses" | "frame";

/**
 * Nouvelle commande (SPEC §8): « Commande complète » (the 3-step wizard) or « Monture seule »
 * (a frame sold over the counter). The choice is kept in the URL (?type=frame).
 */
export function NewOrderPage({ data, initialMode }: { data: NewOrderData; initialMode: NewOrderMode }) {
  const t = useTranslations("frameSale");
  const router = useRouter();
  const pathname = usePathname();
  const [mode, setMode] = useState<NewOrderMode>(initialMode);

  const modeSwitch = (
    <ChoiceChips
      label={t("modeLabel")}
      className="mb-5"
      value={mode}
      onChange={(v) => {
        const next = v as NewOrderMode;
        setMode(next);
        router.replace(next === "frame" ? `${pathname}?type=frame` : pathname, { scroll: false });
      }}
      options={[
        { value: "glasses", label: t("modeGlasses") },
        { value: "frame", label: t("modeFrame") },
      ]}
    />
  );

  return mode === "frame" ? <FrameSaleForm data={data} modeSwitch={modeSwitch} /> : <NewOrderWizard data={data} modeSwitch={modeSwitch} />;
}

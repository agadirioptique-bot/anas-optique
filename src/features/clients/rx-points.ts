import type { EyePrescription } from "@/features/orders/lib/prescription";

/** The order_overview columns the "Évolution de la vue" chart needs. */
export interface RxOrder {
  id: string | null;
  display_number: string | null;
  status: string | null;
  created_at: string | null;
  re_sph: number | null;
  re_cyl: number | null;
  re_axis: number | null;
  re_add: number | null;
  le_sph: number | null;
  le_cyl: number | null;
  le_axis: number | null;
  le_add: number | null;
}

export interface RxPoint {
  /**
   * One value per order, used as the X axis key. Two orders of the same day share their date
   * label; with the date as key the chart found the hovered point by label and always showed
   * the first order of that day (QA 2026-12-01).
   */
  key: string;
  number: string;
  at: string;
  sphOd: number | null;
  sphOg: number | null;
  cylOd: number | null;
  cylOg: number | null;
  addOd: number | null;
  od: EyePrescription;
  og: EyePrescription;
}

/** Non-cancelled orders with a prescription, oldest first. */
export function rxPoints(orders: readonly RxOrder[]): RxPoint[] {
  return orders
    .filter((o) => o.status !== "cancelled" && !!o.created_at && (o.re_sph !== null || o.le_sph !== null || !!o.re_cyl || !!o.le_cyl))
    .sort((a, b) => a.created_at!.localeCompare(b.created_at!))
    .map((o, i) => ({
      key: o.id ?? `${o.created_at}-${i}`,
      number: o.display_number ?? "",
      at: o.created_at!,
      sphOd: o.re_sph,
      sphOg: o.le_sph,
      cylOd: o.re_cyl || null,
      cylOg: o.le_cyl || null,
      addOd: o.re_add,
      od: { sph: o.re_sph, cyl: o.re_cyl, axis: o.re_axis, add: o.re_add },
      og: { sph: o.le_sph, cyl: o.le_cyl, axis: o.le_axis, add: o.le_add },
    }));
}

import { afterAll, beforeAll, describe, expect, it } from "vitest";
import type { Json } from "@/types/database";
import { expectDbError, hasDbEnv, ownFrameOrder, setupFixtures, type Fixtures } from "./fixtures";

type Sold = { order_id: string; display_number: string };

/** « Monture seule » (SPEC §8): a frame sold over the counter, no client, no slip, paid and delivered at once. */
describe.skipIf(!hasDbEnv)("frame sale (create_frame_sale)", () => {
  let f: Fixtures;
  let frame: string;
  let accessory: string;

  beforeAll(async () => {
    f = await setupFixtures();
    frame = await f.newFrameCategory("sale"); // 200 DH
    const { data: type } = await f.service.from("product_types").select("id").eq("key", "accessories").single();
    const { data: acc, error } = await f.admin
      .from("product_categories")
      .insert({ product_type_id: type!.id, name: `Test étui ${Date.now()}`, sale_price: 30 })
      .select("id")
      .single();
    if (error) throw error;
    accessory = acc.id;
    await f.addStock(f.storeA, frame, 2);
    await f.addStock(f.storeA, accessory, 3);
  });

  afterAll(async () => {
    if (accessory) await f.admin.from("product_categories").update({ is_archived: true }).eq("id", accessory);
    await f?.cleanup();
  });

  const sale = (extra: Record<string, unknown> = {}) =>
    ({ store_id: f.storeA, items: [{ category_id: frame, qty: 1 }], total: 200, method_id: f.ids.cash, ...extra }) as unknown as Json;

  it("sells a frame without client: delivered, paid in full, stock down, automatic V number", async () => {
    const { data, error } = await f.secretary.rpc("create_frame_sale", {
      payload: sale({ items: [{ category_id: frame, qty: 1 }, { category_id: accessory, qty: 2 }], total: 280 }),
    });
    expect(error).toBeNull();
    const sold = data as Sold;
    expect(sold.display_number).toMatch(/^TSA-V-\d+$/);

    const { data: o } = await f.secretary.from("order_overview").select("status, kind, client_id, total, paid, balance, delivered_at").eq("id", sold.order_id).single();
    expect(o).toMatchObject({ status: "delivered", kind: "frame_sale", client_id: null, total: 280, paid: 280, balance: 0 });
    expect(o!.delivered_at).not.toBeNull();
    expect(await f.stockOf(f.secretary, f.storeA, frame)).toBe(1);
    expect(await f.stockOf(f.secretary, f.storeA, accessory)).toBe(1);

    // The next sale of the store takes the next number.
    const next = await f.secretary.rpc("create_frame_sale", { payload: sale() });
    expect(next.error).toBeNull();
    const n = (s: string) => Number(s.split("-").pop());
    expect(n((next.data as Sold).display_number)).toBe(n(sold.display_number) + 1);
    expect(await f.stockOf(f.secretary, f.storeA, frame)).toBe(0);

    // A super admin cancels it: the frame comes back to the store.
    const cancelled = await f.admin.rpc("cancel_order", {
      p_order_id: (next.data as Sold).order_id,
      p_reason_id: f.ids.cancelReason,
      p_note: "Test",
      p_refund_amount: 200,
      p_refund_method_id: f.ids.cash,
    });
    expect(cancelled.error).toBeNull();
    expect(await f.stockOf(f.admin, f.storeA, frame)).toBe(1);
  });

  it("refuses what is not a frame sale", async () => {
    const empty = await f.newFrameCategory("empty"); // no stock
    expectDbError((await f.secretary.rpc("create_frame_sale", { payload: sale({ items: [{ category_id: empty, qty: 1 }] }) })).error, "NO_STOCK");
    expectDbError((await f.secretary.rpc("create_frame_sale", { payload: sale({ total: 199 }) })).error, "TOTAL_BELOW_ITEMS");
    expectDbError((await f.secretary.rpc("create_frame_sale", { payload: sale({ items: [{ category_id: accessory, qty: 1 }], total: 30 }) })).error, "FRAME_RULE");
    expectDbError((await f.secretary.rpc("create_frame_sale", { payload: sale({ items: [{ category_id: frame, qty: 2 }], total: 400 }) })).error, "FRAME_RULE");
    expectDbError((await f.secretary.rpc("create_frame_sale", { payload: sale({ method_id: null }) })).error, "INVALID_INPUT");
    expectDbError((await f.secretary.rpc("create_frame_sale", { payload: sale({ store_id: f.storeB }) })).error, "FORBIDDEN");
  });

  it("keeps booklet V for frame sales; a usual order still needs a client", async () => {
    expectDbError((await f.secretary.rpc("create_order", { payload: ownFrameOrder(f, f.storeA, { booklet: "V" }) as unknown as Json })).error, "INVALID_INPUT");
  });

  it("counts in the revenue but not in the workshop times", async () => {
    const today = new Date().toISOString().slice(0, 10);
    const before = (await f.admin.rpc("kpi_summary", { p_from: today, p_to: today, p_store_id: f.storeA })).data as Record<string, number>;
    await f.addStock(f.storeA, frame, 1);
    const sold = await f.secretary.rpc("create_frame_sale", { payload: sale({ total: 250 }) });
    expect(sold.error).toBeNull();
    const after = (await f.admin.rpc("kpi_summary", { p_from: today, p_to: today, p_store_id: f.storeA })).data as Record<string, number>;
    expect(Number(after.revenue) - Number(before.revenue)).toBe(250);
    expect(Number(after.collected) - Number(before.collected)).toBe(250);
    expect(after.workshop_days_delivered).toEqual(before.workshop_days_delivered);
  });
});

import { afterAll, beforeAll, describe, expect, it } from "vitest";
import type { Json } from "@/types/database";
import { expectDbError, hasDbEnv, ownFrameOrder, setupFixtures, type Db, type Fixtures } from "./fixtures";

/**
 * Lab account (SPEC §3, §6, §7): sees the orders sent to the lab without client nor money, sends them
 * back to their store, and can do nothing else.
 */
describe.skipIf(!hasDbEnv)("lab account", () => {
  let f: Fixtures;
  let lab: Db;
  let labId: string;

  beforeAll(async () => {
    f = await setupFixtures();
    ({ lab, labId } = await f.signInLab());
  });

  afterAll(async () => {
    // Not left active on dev: it would receive every alert of the test orders.
    if (labId) await f.service.from("profiles").update({ is_active: false }).eq("id", labId);
    await f?.cleanup();
  });

  async function newOrder(extra: Record<string, unknown> = {}) {
    const { data, error } = await f.secretary.rpc("create_order", { payload: ownFrameOrder(f, f.storeA, extra) as Json });
    if (error) throw error;
    return data as { order_id: string; display_number: string };
  }
  const move = (db: Db, id: string, to: "confirmed" | "in_workshop" | "prepared" | "in_store") =>
    db.rpc("change_order_status", { p_order_id: id, p_to_status: to });
  const labRow = async (id: string) => {
    const { data, error } = await lab.rpc("lab_orders");
    if (error) throw error;
    return data.find((o) => o.id === id);
  };
  const notes = async (db: Db, kind: string, orderId: string) => {
    const { data, error } = await db.from("notifications").select("params, link, read_at").eq("kind", kind).contains("params", { order_id: orderId });
    if (error) throw error;
    return data;
  };

  it("has no store, whatever is asked", async () => {
    const { error } = await f.service.from("profiles").update({ role: "lab", store_id: f.storeA }).eq("id", labId);
    expect(error).toBeNull();
    expect((await f.service.from("profiles").select("role, store_id").eq("id", labId).single()).data).toEqual({ role: "lab", store_id: null });
  });

  it("reads no order, client, price, stock, cost or log directly", async () => {
    await newOrder();
    const tables = [
      "orders", "order_overview", "order_numbers", "order_balances", "order_items", "order_treatments", "order_status_history", "payments", "clients",
      "product_categories", "product_types", "stock_movements", "stock_levels", "stock_overview", "category_thresholds",
      "transfers", "purchases", "purchase_lines", "supplier_payments", "suppliers", "charges", "charge_locations", "recurring_charges", "audit_log",
    ] as const;
    for (const table of tables) {
      const { data, error } = await lab.from(table as "orders").select("*").limit(1);
      expect({ data, error }, table).toEqual({ data: [], error: null });
    }
    // Only its own profile.
    expect((await lab.from("profiles").select("id")).data).toEqual([{ id: labId }]);
    expect((await lab.rpc("search_global", { q: "Client Test" })).data).toEqual({ clients: [], orders: [] });
    expect((await lab.from("clients").insert({ full_name: "Intrus", phone_e164: f.newPhone() })).error).not.toBeNull();
  });

  it("sees an order only once it is sent to the lab, without client nor money", async () => {
    const order = await newOrder();
    expect(await labRow(order.order_id)).toBeUndefined();

    expect((await move(f.secretary, order.order_id, "in_workshop")).error).toBeNull();
    const row = await labRow(order.order_id);
    expect(row).toMatchObject({ display_number: order.display_number, store_name: "Test Succursale A", status: "in_workshop", client_own_frame: true, sent_at: null });
    expect(row!.lens_type).not.toBeNull();
    expect(row!.treatments).toHaveLength(1);
    expect(Object.keys(row!).filter((k) => /client(?!_own_frame)|phone|total|paid|balance|amount|price|discount|revenue/.test(k))).toEqual([]);

    expect(await notes(lab, "lab_order_received", order.order_id)).toMatchObject([{ link: "/workshop", read_at: null }]);
  });

  it("sends the pair back: admin and store notified, then the store confirms the arrival", async () => {
    const order = await newOrder();
    expectDbError((await lab.rpc("lab_send_order", { p_order_id: order.order_id })).error, "INVALID_STATUS_CHANGE");
    await move(f.secretary, order.order_id, "in_workshop");

    // A secretary can't mark it ready herself, nor through the lab's function.
    expectDbError((await move(f.secretary, order.order_id, "prepared")).error, "FORBIDDEN");
    expectDbError((await f.secretary.rpc("lab_send_order", { p_order_id: order.order_id })).error, "FORBIDDEN");
    expectDbError((await f.secretary.rpc("lab_orders")).error, "FORBIDDEN");

    expect((await lab.rpc("lab_send_order", { p_order_id: order.order_id })).error).toBeNull();
    const sent = await labRow(order.order_id);
    expect(sent!.status).toBe("prepared");
    expect(sent!.sent_at).not.toBeNull();
    expectDbError((await lab.rpc("lab_send_order", { p_order_id: order.order_id })).error, "INVALID_STATUS_CHANGE");

    for (const db of [f.admin, f.secretary]) {
      const ready = await notes(db, "order_ready", order.order_id);
      expect(ready).toHaveLength(1);
      expect(ready[0]).toMatchObject({ link: `/orders/${order.order_id}`, params: { display_number: order.display_number, store_name: "Test Succursale A", by: "Test Laboratoire" } });
    }
    expect(await notes(lab, "order_ready", order.order_id)).toEqual([]);
    // Its "to do" alert is done.
    expect((await notes(lab, "lab_order_received", order.order_id))[0].read_at).not.toBeNull();
    // The history says who did it.
    const { data: history } = await f.admin.from("order_status_history").select("changed_by").eq("order_id", order.order_id).eq("to_status", "prepared").single();
    expect(history!.changed_by).toBe(labId);

    expect((await move(f.secretary, order.order_id, "in_store")).error).toBeNull();
    expect((await labRow(order.order_id))!.status).toBe("in_store");
  });

  it("comes back to do after a step back, and warns the lab when cancelled", async () => {
    const order = await newOrder();
    await move(f.secretary, order.order_id, "in_workshop");
    await lab.rpc("lab_send_order", { p_order_id: order.order_id });
    expect((await move(f.admin, order.order_id, "in_workshop")).error).toBeNull();
    expect(await labRow(order.order_id)).toMatchObject({ status: "in_workshop", sent_at: null });
    expect(await notes(lab, "lab_order_received", order.order_id)).toHaveLength(2);

    expect((await f.admin.rpc("cancel_order", { p_order_id: order.order_id, p_reason_id: f.ids.cancelReason })).error).toBeNull();
    expect(await labRow(order.order_id)).toBeUndefined();
    expect(await notes(lab, "lab_order_cancelled", order.order_id)).toHaveLength(1);
  });

  it("can't use any other function", async () => {
    const order = await newOrder();
    const id = order.order_id;
    const { data: row } = await f.admin.from("orders").select("client_id").eq("id", id).single();
    const today = new Date().toISOString().slice(0, 10);
    const labStore = (await f.admin.from("stores").select("id").eq("kind", "lab").single()).data!.id;
    const calls = {
      create_order: lab.rpc("create_order", { payload: ownFrameOrder(f, f.storeA) as Json }),
      create_order_lab: lab.rpc("create_order", { payload: ownFrameOrder(f, labStore) as Json }),
      change_order_status: move(lab, id, "in_workshop"),
      add_payment: lab.rpc("add_payment", { p_order_id: id, p_amount: 10, p_method_id: f.ids.cash }),
      deliver_order: lab.rpc("deliver_order", { p_order_id: id }),
      cancel_order: lab.rpc("cancel_order", { p_order_id: id, p_reason_id: f.ids.cancelReason }),
      client_directory: lab.rpc("client_directory", {}),
      client_order_stats: lab.rpc("client_order_stats", { p_client_id: row!.client_id! }),
      user_names: lab.rpc("user_names", { p_ids: [f.adminId] }),
      admin_contacts: lab.rpc("admin_contacts"),
      order_discount_events: lab.rpc("order_discount_events", { p_order_id: id }),
      admin_list_users: lab.rpc("admin_list_users"),
      kpi_summary: lab.rpc("kpi_summary", { p_from: today, p_to: today }),
      record_damage: lab.rpc("record_damage", { p_store_id: labStore, p_category_id: f.ids.frameType, p_qty: 1, p_reason: "x" }),
    };
    for (const [name, call] of Object.entries(calls)) expectDbError((await call).error ?? { message: `${name} accepted` }, "FORBIDDEN");
  });

  it("is closed to a deactivated lab account at once", async () => {
    await f.service.from("profiles").update({ is_active: false }).eq("id", labId);
    expectDbError((await lab.rpc("lab_orders")).error, "FORBIDDEN");
    await f.service.from("profiles").update({ is_active: true }).eq("id", labId);
    expect((await lab.rpc("lab_orders")).error).toBeNull();
  });
});

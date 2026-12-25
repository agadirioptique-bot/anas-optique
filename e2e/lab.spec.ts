import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { createClient } from "@supabase/supabase-js";
import { expect as baseExpect, test, type Page } from "@playwright/test";
import type { Database } from "../src/types/database";

/**
 * Lab account against the DEV project (SPEC §3, §8): an order sent by a secretary appears on the lab's
 * open page by itself, without client nor amount; one button sends it back; the admin and the store are
 * notified; the store confirms the arrival. Accounts come from `npm run e2e:accounts`.
 */
const file = join(process.cwd(), "e2e/.auth/accounts.json");
type Account = { email: string; password: string };
const accounts = existsSync(file)
  ? (JSON.parse(readFileSync(file, "utf8")) as { secretary: Account; admin: Account; lab?: Account; storePrefix: string })
  : null;

test.skip(!accounts?.lab || !process.env.NEXT_PUBLIC_SUPABASE_URL, "run `npm run e2e:accounts` first");
// A dev server (next dev) can take several seconds per page on a busy machine.
test.describe.configure({ mode: "serial", timeout: 240_000 });
const expect = baseExpect.configure({ timeout: 30_000 });

const HOME = { secretary: /\/fr\/orders$/, admin: /\/fr\/dashboard$/, lab: /\/fr\/workshop$/ } as const;
type Who = keyof typeof HOME;
const CLIENT = "Cliente Confidentielle E2E";
const STORE = "Test Succursale A";

const shot = (page: Page, name: string) =>
  page.screenshot({ path: `test-results/screens/${name}.png`, fullPage: true, caret: "initial", animations: "disabled" });

async function signIn(page: Page, who: Who) {
  const { email, password } = accounts![who]!;
  await page.goto("/fr/login");
  await page.locator("#email").fill(email);
  await page.locator("#password").fill(password);
  await page.locator("form button[type=submit]").click();
  await expect(page).toHaveURL(HOME[who], { timeout: 60_000 });
}

async function db(who: Who) {
  const client = createClient<Database>(process.env.NEXT_PUBLIC_SUPABASE_URL!, process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY!, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { error } = await client.auth.signInWithPassword(accounts![who]!);
  if (error) throw error;
  return client;
}

/** Resolves once the page listens to its notifications: the server says so a few seconds after the page is shown. */
function realtimeReady(page: Page) {
  return new Promise<void>((resolve) => {
    page.on("websocket", (ws) => {
      ws.on("framereceived", ({ payload }) => {
        if (String(payload).includes("Subscribed to PostgreSQL")) resolve();
      });
    });
  });
}

/** An order created and sent to the lab by the secretary (her own session, like the app does). */
async function sendOrderToLab() {
  const secretary = await db("secretary");
  const { data: store } = await secretary.from("stores").select("id").eq("prefix", accounts!.storePrefix).single();
  const { data: lens } = await secretary.from("settings_list_items").select("id").eq("list_key", "lens_types").eq("code", "single_vision").single();
  const { data: required } = await secretary.from("custom_fields").select("key, field_type, is_builtin").eq("visibility", "required");
  const fields: Record<string, unknown> = {};
  for (const f of required ?? []) if (f.is_builtin && f.key !== "prescription_photo" && f.key !== "vision_type") fields[f.key] = f.field_type === "number" ? 32 : "Test";
  const created = await secretary.rpc("create_order", {
    payload: {
      store_id: store!.id,
      slip_number: Number(String(Date.now()).slice(-8)),
      new_client: { full_name: CLIENT, phone_e164: `+2126${Math.floor(10_000_000 + Math.random() * 89_999_999)}`, has_whatsapp: false },
      client_own_frame: true,
      lens_type_id: lens!.id,
      subtotal: 777,
      ...fields,
    } as never,
  });
  if (created.error) throw created.error;
  const { order_id, display_number } = created.data as { order_id: string; display_number: string };
  const sent = await secretary.rpc("change_order_status", { p_order_id: order_id, p_to_status: "in_workshop" });
  if (sent.error) throw sent.error;
  return { orderId: order_id, number: display_number };
}

let orderId = "";
let number = "";

test("lab: the order appears by itself, without client nor amount, and goes back with one button", async ({ page }) => {
  const subscribed = realtimeReady(page);
  await signIn(page, "lab");
  await expect(page.getByRole("heading", { level: 1, name: "Laboratoire" })).toBeVisible();
  await expect(page.getByTestId("sidebar").getByRole("link", { name: /Nouvelle commande|Commandes|Clients|Stock/ })).toHaveCount(0);
  await subscribed;

  ({ orderId, number } = await sendOrderToLab());
  // No reload: the alert and the card arrive through Realtime.
  await expect(page.getByText("Nouvelle commande au laboratoire").first()).toBeVisible();
  const card = page.getByTestId(`lab-card-${number}`);
  await expect(card).toBeVisible();
  await expect(card).toContainText(STORE);
  await expect(card).toContainText("Monture du client");
  // Nothing about the client nor the money, not even in the page's data.
  const html = await page.content();
  expect(html).not.toContain(CLIENT);
  expect(html).not.toContain("777");
  await shot(page, "lab-todo");

  await card.getByRole("button", { name: `Prête — envoyer à ${STORE}` }).click();
  await expect(page.getByText(`${number} envoyée à ${STORE}`)).toBeVisible();
  await expect(card).toHaveCount(0);
  await page.getByRole("radio", { name: /^Envoyées/ }).click();
  await expect(card).toContainText("Pas encore reçue");
  await shot(page, "lab-sent");
});

test("lab: every other page is closed; phone layout", async ({ page }) => {
  await signIn(page, "lab");
  for (const path of ["/orders", `/orders/${orderId}`, "/orders/new", "/clients", "/stock", "/stock/transfers", "/dashboard", "/purchases", "/charges", "/settings"]) {
    await page.goto(`/fr${path}`);
    await expect(page.getByTestId("access-denied"), path).toBeVisible();
  }
  await page.setViewportSize({ width: 375, height: 812 });
  await page.goto("/fr/workshop");
  await expect(page.getByRole("heading", { level: 1, name: "Laboratoire" })).toBeVisible();
  await expect(page.getByTestId("mobile-nav").getByRole("link")).toHaveCount(2);
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
  await shot(page, "lab-mobile");
  await page.goto("/fr/notifications");
  await expect(page.getByRole("heading", { level: 1, name: "Notifications" })).toBeVisible();
});

test("admin and secretary are told; the store confirms the arrival", async ({ page }) => {
  await signIn(page, "admin");
  await page.goto("/fr/notifications");
  await expect(page.locator('[data-kind="order_ready"]').filter({ hasText: `${number} est prête, envoyée à ${STORE} par E2E Laboratoire.` })).toBeVisible();
  await shot(page, "lab-admin-notification");
  await page.context().clearCookies();

  await signIn(page, "secretary");
  await page.goto("/fr/notifications");
  await page.locator('[data-kind="order_ready"]').filter({ hasText: number }).click();
  await expect(page).toHaveURL(new RegExp(`/fr/orders/${orderId}$`));
  await expect(page.getByTestId("order-status")).toContainText("Préparée");
  await page.getByTestId("next-step").filter({ hasText: "Arrivée en succursale" }).click();
  await expect(page.getByTestId("order-status")).toContainText("En succursale");
  await page.context().clearCookies();

  await signIn(page, "lab");
  await page.getByRole("radio", { name: /^Envoyées/ }).click();
  await expect(page.getByTestId(`lab-card-${number}`)).toContainText("Reçue par la succursale");
});

test.afterAll(async () => {
  if (!orderId) return;
  const admin = await db("admin");
  const { data: reason } = await admin.from("settings_list_items").select("id").eq("list_key", "cancel_reasons").eq("code", "other").single();
  await admin.rpc("cancel_order", { p_order_id: orderId, p_reason_id: reason!.id, p_note: "E2E lab", p_refund_amount: 0 });
});

test("the admin can invite a lab account: no store to choose", async ({ page }) => {
  await signIn(page, "admin");
  await page.goto("/fr/settings?tab=users");
  await expect(page.getByTestId("users-list").getByText("E2E Laboratoire")).toBeVisible();
  await page.getByRole("button", { name: "Inviter" }).click();
  await page.locator("#inv-role").click();
  await page.getByRole("option", { name: "Laboratoire" }).click();
  await expect(page.locator("#inv-loc")).toHaveValue("Laboratoire (toutes les succursales)");
  await expect(page.locator("#inv-loc")).toBeDisabled();
  await shot(page, "lab-invite");
});

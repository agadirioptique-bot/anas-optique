"use server";

import { getSessionUser } from "@/features/auth/session";
import { dbErrorCode, fail, ok, type ActionResult } from "@/lib/errors";
import { createClient } from "@/lib/supabase/server";
import { sendLabOrderSchema } from "./schemas";

/** « Prête — envoyer à la succursale »: `lab_send_order` checks the role and the status, and notifies the admin and the store. */
export async function sendLabOrder(input: unknown): Promise<ActionResult> {
  if (!(await getSessionUser())) return fail("forbidden");
  const p = sendLabOrderSchema.safeParse(input);
  if (!p.success) return fail("invalidInput");
  const { error } = await (await createClient()).rpc("lab_send_order", { p_order_id: p.data.orderId });
  return error ? fail(dbErrorCode(error)) : ok(undefined);
}

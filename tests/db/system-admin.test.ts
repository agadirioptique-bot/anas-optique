import { randomBytes } from "node:crypto";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { expectDbError, hasDbEnv, setupFixtures, signIn, type Db, type Fixtures } from "./fixtures";

/**
 * Hidden maintenance / break-glass super admin (is_system): a real super admin that signs in and
 * sees the platform, but is hidden from the app's user management and cannot be touched from it.
 * Its actions stay recorded (nothing filters the audit log / history).
 */
describe.skipIf(!hasDbEnv)("system (developer) super admin", () => {
  let f: Fixtures;
  const email = `opticor-test-system-${Date.now()}@example.com`;
  const password = randomBytes(24).toString("base64url");
  const number = `+2126${String(Date.now()).slice(-8)}`;
  let systemId: string;
  let systemClient: Db;

  beforeAll(async () => {
    f = await setupFixtures();
    const { data, error } = await f.service.auth.admin.createUser({ email, password, email_confirm: true });
    if (error) throw error;
    systemId = data.user.id;
    const { error: upsertError } = await f.service.from("profiles").upsert({
      id: systemId,
      email,
      full_name: "Support technique",
      role: "super_admin",
      store_id: null,
      is_active: true,
      is_system: true,
    });
    if (upsertError) throw upsertError;
    systemClient = await signIn(email, password);
  });

  afterAll(async () => {
    if (systemId) await f?.service.auth.admin.deleteUser(systemId);
    await f?.cleanup();
  });

  it("is a working super admin (can read the admin-only user list)", async () => {
    const { data, error } = await systemClient.rpc("admin_list_users");
    expect(error).toBeNull();
    // It sees the real admin, and never itself (a system account is filtered out everywhere).
    expect(data!.some((u) => u.id === f.adminId)).toBe(true);
    expect(data!.some((u) => u.id === systemId)).toBe(false);
  });

  it("is hidden from Settings › Users for a normal super admin", async () => {
    const { data, error } = await f.admin.rpc("admin_list_users");
    expect(error).toBeNull();
    expect(data!.some((u) => u.id === systemId)).toBe(false);
  });

  it("is never offered to a secretary as a WhatsApp contact, even with a number", async () => {
    await f.service.from("profiles").update({ whatsapp_e164: number }).eq("id", systemId);
    const { data, error } = await f.secretary.rpc("admin_contacts");
    expect(error).toBeNull();
    expect(data!.some((c) => c.id === systemId)).toBe(false);
  });

  it("cannot be edited or disabled from the app", async () => {
    expectDbError(
      (await f.admin.rpc("admin_update_user_access", { p_user_id: systemId, p_role: "secretary", p_store_id: f.storeA, p_is_active: false })).error,
      "FORBIDDEN",
    );
    const { data } = await f.service.from("profiles").select("role, is_active, is_system").eq("id", systemId).single();
    expect(data).toMatchObject({ role: "super_admin", is_active: true, is_system: true });
  });

  it("does not count toward the last-super-admin guard", async () => {
    // A hidden account must not keep the business "covered": if the real admin is the only visible
    // super admin, demoting it is refused even though the hidden super admin also exists.
    const { data: others } = await f.service
      .from("profiles")
      .select("id")
      .eq("role", "super_admin")
      .eq("is_active", true)
      .eq("is_system", false)
      .neq("id", f.adminId);
    if (others && others.length > 0) return; // other visible super admins on this dev: the guard won't fire.
    expectDbError(
      (await systemClient.rpc("admin_update_user_access", { p_user_id: f.adminId, p_role: "secretary", p_store_id: f.storeA, p_is_active: false })).error,
      "LAST_SUPER_ADMIN",
    );
  });
});

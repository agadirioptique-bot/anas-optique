import type { AppRole } from "@/lib/permissions";

export interface SessionUser {
  id: string;
  fullName: string;
  email: string;
  role: AppRole;
  /** Required for secretaries, null for super admins and the lab. */
  storeId: string | null;
}

export interface StoreSummary {
  id: string;
  name: string;
  kind: "store" | "lab";
  prefix: string;
}

/** The user's own place: a secretary's store, the lab for a lab account, none for a super admin. */
export function ownLocation(user: SessionUser, stores: StoreSummary[]): StoreSummary | undefined {
  return user.role === "lab" ? stores.find((s) => s.kind === "lab") : stores.find((s) => s.id === user.storeId);
}

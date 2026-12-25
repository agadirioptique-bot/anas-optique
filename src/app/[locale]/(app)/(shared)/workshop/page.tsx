import { pageMetadata } from "@/components/shared/placeholder-page";
import { requireUser, rolePage } from "@/features/auth/guards";
import { getVisibleStores } from "@/features/auth/session";
import { getOrderReference } from "@/features/orders/queries";
import { getActiveStore } from "@/features/shell/store-scope";
import { LabPage } from "@/features/workshop/components/lab-page";
import { WorkshopPage } from "@/features/workshop/components/workshop-page";
import { getLabOrders, getWorkshopQueue } from "@/features/workshop/queries";

export const generateMetadata = pageMetadata("workshop");

export default rolePage(["super_admin", "lab"], async function Page() {
  const user = await requireUser();
  if (user.role === "lab") {
    const [orders, { stuckDays }] = await Promise.all([getLabOrders(), getOrderReference()]);
    return <LabPage orders={orders} stuckDays={stuckDays} />;
  }
  const stores = await getVisibleStores(user);
  const active = await getActiveStore(user, stores);
  // Top-bar store selector (SPEC §11): one store, or every store with a store pill on each card.
  const storeId = active === "all" ? null : active;
  const [orders, reference] = await Promise.all([getWorkshopQueue(storeId), getOrderReference()]);
  return (
    <WorkshopPage
      orders={orders}
      stuckDays={reference.stuckDays}
      storeName={stores.find((s) => s.id === storeId)?.name ?? null}
      methods={reference.paymentMethods}
      reasons={reference.cancelReasons}
    />
  );
});

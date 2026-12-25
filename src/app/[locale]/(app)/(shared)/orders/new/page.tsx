import { pageMetadata } from "@/components/shared/placeholder-page";
import { requireUser, staffPage } from "@/features/auth/guards";
import { getVisibleStores } from "@/features/auth/session";
import { NewOrderPage } from "@/features/orders/new/components/new-order-page";
import { getNewOrderData } from "@/features/orders/new/data";
import { getActiveStore } from "@/features/shell/store-scope";

export const generateMetadata = pageMetadata("newOrder");

export default staffPage(async function Page({ searchParams }: PageProps<"/[locale]/orders/new">) {
  const user = await requireUser();
  const { client, type } = await searchParams;
  const activeStore = await getActiveStore(user, await getVisibleStores(user));
  const clientId = typeof client === "string" && /^[0-9a-f-]{36}$/i.test(client) ? client : null;
  const data = await getNewOrderData(user, activeStore, clientId);
  // « Monture seule » (?type=frame) unless the page was opened for a client (« Nouvelle commande pour ce client »).
  return <NewOrderPage data={data} initialMode={type === "frame" && !clientId ? "frame" : "glasses"} />;
});

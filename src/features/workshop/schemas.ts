import { z } from "zod";

export const sendLabOrderSchema = z.object({ orderId: z.uuid() });

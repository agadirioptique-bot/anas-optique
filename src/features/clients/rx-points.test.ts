import { describe, expect, it } from "vitest";
import { rxPoints, type RxOrder } from "./rx-points";

const order = (patch: Partial<RxOrder>): RxOrder => ({
  id: "o",
  display_number: "SAHA-00001",
  status: "confirmed",
  created_at: "2026-11-26T10:00:00Z",
  re_sph: -2,
  re_cyl: -0.75,
  re_axis: 90,
  re_add: null,
  le_sph: -1.5,
  le_cyl: null,
  le_axis: null,
  le_add: null,
  ...patch,
});

describe("rxPoints", () => {
  it("gives two orders of the same day their own key and data (QA 2026-12-01)", () => {
    const points = rxPoints([
      order({ id: "b", display_number: "SAHA-00009", created_at: "2026-11-26T16:18:00Z", re_sph: -2.75 }),
      order({ id: "a", display_number: "SAHA-00008", created_at: "2026-11-26T15:02:00Z", re_sph: -2 }),
      order({ id: "c", display_number: "CHE-00008", status: "cancelled" }),
    ]);
    expect(points.map((p) => [p.key, p.number, p.sphOd])).toEqual([
      ["a", "SAHA-00008", -2],
      ["b", "SAHA-00009", -2.75],
    ]);
    expect(new Set(points.map((p) => p.key)).size).toBe(points.length);
    expect(points[1].od).toEqual({ sph: -2.75, cyl: -0.75, axis: 90, add: null });
    expect(points[1].og).toEqual({ sph: -1.5, cyl: null, axis: null, add: null });
  });

  it("skips orders without any prescription", () => {
    expect(rxPoints([order({ re_sph: null, le_sph: null, re_cyl: null, le_cyl: null })])).toEqual([]);
  });

  it("leaves Excel history lines without a date out of the timeline (SPEC §12)", () => {
    const points = rxPoints([
      order({ id: "undated", display_number: "HIS-00300", status: "delivered", created_at: null }),
      order({ id: "dated", display_number: "HIS-00301", status: "delivered", created_at: "2022-03-01T11:00:00Z" }),
    ]);
    expect(points.map((p) => p.key)).toEqual(["dated"]);
  });
});

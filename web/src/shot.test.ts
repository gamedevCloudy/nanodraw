import { expect, test } from "vitest";
import { fitShot } from "./shot";

test("fitShot caps the long side and does not upscale past 2x", () => {
  expect(fitShot(4000, 2000)).toEqual({ width: 1920, height: 960, scale: 0.48 });
  expect(fitShot(100, 50)).toEqual({ width: 200, height: 100, scale: 2 });
  expect(fitShot(1000, 1000)).toEqual({ width: 1920, height: 1920, scale: 1.92 });
  expect(fitShot(0, 10).width).toBe(2);
});

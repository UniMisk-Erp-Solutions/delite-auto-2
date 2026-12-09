import { describe, expect, it } from "vitest";
import { sniffImage } from "./sniff.ts";

const bytes = (...b: number[]) => new Uint8Array(b);
const text = (s: string) => new TextEncoder().encode(s);

describe("sniffImage", () => {
  it("recognises the three allowed image formats", () => {
    expect(sniffImage(bytes(0xff, 0xd8, 0xff, 0xe0))?.mime).toBe("image/jpeg");
    expect(sniffImage(bytes(0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a))?.mime).toBe("image/png");
    expect(sniffImage(text("RIFF0000WEBPVP8 "))?.mime).toBe("image/webp");
  });
  it("rejects anything merely renamed to an image", () => {
    for (const fake of ["<svg onload=alert(1)>", "<!doctype html><script>", "MZ\u0090\u0000", "GIF89a", "RIFF0000WAVE", ""]) expect(sniffImage(text(fake)), fake).toBeNull();
  });
});

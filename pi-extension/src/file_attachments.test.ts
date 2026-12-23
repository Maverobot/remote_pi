import fs from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, test, vi } from "vitest";
import { appendAttachments, parseAttachments, saveAttachments } from "./file_attachments.js";

describe("exclusive attachment writes", () => {
  const file = { name: "build.log", mime: "text/plain", data: "QUJD" };
  let home: string;

  beforeEach(() => {
    home = fs.mkdtempSync(join(tmpdir(), "file-attachments-"));
    vi.stubEnv("REMOTE_PI_HOME", home);
  });

  afterEach(() => {
    vi.restoreAllMocks();
    vi.unstubAllEnvs();
    fs.rmSync(home, { recursive: true, force: true });
  });

  test("EEXIST reserves the colliding name and retries exclusively", () => {
    const write = fs.writeFileSync;
    const spy = vi.spyOn(fs, "writeFileSync").mockImplementationOnce((path, data, options) => {
      write(path, "original", { flag: "wx" });
      write(path, data, options); // force a real EEXIST on every filesystem
    });
    const saved = saveAttachments([file, file])!;
    expect(saved.files.map((ref) => ref.name)).toEqual(["build-1.log", "build-2.log"]);
    expect(fs.readFileSync(String(spy.mock.calls[0][0]), "utf8")).toBe("original");
    for (const [, , options] of spy.mock.calls) expect(options).toEqual({ flag: "wx", mode: 0o600 });
  });

  test("repeated EEXIST is bounded and rolls back the batch", () => {
    const error = Object.assign(new Error("collision"), { code: "EEXIST" });
    const spy = vi.spyOn(fs, "writeFileSync").mockImplementation(() => { throw error; });
    expect(() => saveAttachments([file])).toThrow(error);
    expect(spy).toHaveBeenCalledTimes(100);
    expect(fs.existsSync(join(home, ".pi", "remote", "uploads"))).toBe(false);
  });

  test("filesystem-only Greek sigma aliases keep both files", ({ skip }) => {
    fs.writeFileSync(join(home, "σ.md"), "probe", { flag: "wx" });
    if (!fs.existsSync(join(home, "ς.md"))) skip();
    const saved = saveAttachments([{ ...file, name: "σ.md" }, { ...file, name: "ς.md", data: "RA==" }])!;
    expect(saved.files.map((ref) => ref.name)).toEqual(["σ.md", "ς-1.md"]);
    expect(saved.files.map((ref) => fs.readFileSync(ref.path, "utf8"))).toEqual(["ABC", "D"]);
  });
});

describe("parseAttachments", () => {
  const ref = { name: "log.txt", mime: "text/plain", size: 3 };
  test.each(["\\reports\\log.txt", "C:reports\\log.txt", "\\\\server", "\\\\server\\/", "\\\\server/\\share"])("leaves unqualified %s untouched", (path) => {
    const text = appendAttachments("caption", [{ ...ref, path }]);
    expect(parseAttachments(text)).toEqual({ text });
  });

  test.each(["/reports/log.txt", "C:\\reports\\log.txt", "d:/reports/log.txt", "\\\\server\\share\\log.txt"])("accepts %s", (path) => {
    const files = [{ ...ref, path }];
    expect(parseAttachments(appendAttachments("caption", files))).toEqual({ text: "caption", files });
  });
});

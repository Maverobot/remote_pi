import { randomUUID } from "node:crypto";
import fs from "node:fs";
import { homedir } from "node:os";
import { extname, join, resolve } from "node:path";
import type { WireFileRef } from "./protocol/types.js";

const RECEIVED_FILES_MAX_BYTES = 4 * 1024 * 1024;
const HEADER = "[remote-pi attachments] The user attached files from the Remote Pi app. They are saved on this machine; read them with your tools if needed.";
const PREFIX = "[remote-pi file] ";

export class InvalidAttachment extends Error {}

function decodeFiles(raw: unknown) {
  if (!Array.isArray(raw)) throw new InvalidAttachment();
  let remaining = RECEIVED_FILES_MAX_BYTES;
  return raw.map((file: unknown) => {
    if (!file || typeof file !== "object" || !("name" in file) || typeof file.name !== "string"
      || !("mime" in file) || typeof file.mime !== "string"
      || !("data" in file) || typeof file.data !== "string"
      || file.data.length > Math.ceil(remaining / 3) * 4) throw new InvalidAttachment();
    const bytes = Buffer.from(file.data, "base64");
    remaining -= bytes.length;
    // Buffer.from silently skips non-alphabet characters and accepts bad padding.
    if (remaining < 0 || bytes.toString("base64") !== file.data) throw new InvalidAttachment();
    return { name: file.name, mime: file.mime, bytes };
  });
}

function utf8Prefix(value: string, limit: number): string {
  let prefix = "";
  for (const char of value) {
    limit -= Buffer.byteLength(char);
    if (limit < 0) break;
    prefix += char;
  }
  return prefix;
}

function uniqueName(raw: string, nextSuffix: Map<string, number>): string {
  let base = raw.slice(Math.max(raw.lastIndexOf("/"), raw.lastIndexOf("\\")) + 1).replace(/\p{Cc}/gu, "");
  if (process.platform === "win32") base = base.replace(/:/g, "_").replace(/[. ]+$/, "");
  if (!base || base === "." || base === "..") base = "file";
  const ext = extname(base);
  function withSuffix(n: number): string {
    const suffix = n ? `-${n}` : "";
    const budget = 200 - suffix.length;
    const keepExt = Buffer.byteLength(ext) <= budget - 4 ? ext : "";
    const stem = base.slice(0, base.length - keepExt.length);
    return utf8Prefix(stem, budget - Buffer.byteLength(keepExt)) + suffix + keepExt;
  }
  const first = withSuffix(0);
  // Reserve aliases too on case-insensitive or normalization-insensitive volumes.
  const key = (name: string) => name.normalize("NFC").toLowerCase();
  let n = nextSuffix.get(key(first)) ?? 0;
  let name = first;
  while (nextSuffix.has(key(name))) name = withSuffix(n++);
  nextSuffix.set(key(first), n || 1);
  nextSuffix.set(key(name), 1);
  return name;
}

function privateDirectory(path: string, created: string[]): void {
  if (fs.mkdirSync(path, { mode: 0o700, recursive: true })) created.push(path);
  // Don't follow a pre-existing symlink out of the upload tree.
  const stat = fs.lstatSync(path);
  if (!stat.isDirectory()) throw new Error("Not an upload directory");
  if ((stat.mode & 0o777) !== 0o700) fs.chmodSync(path, 0o700);
}

export interface SavedAttachments {
  files: WireFileRef[];
  rollback(): void;
}

export function saveAttachments(raw: unknown, sessionId?: string): SavedAttachments | undefined {
  const files = decodeFiles(raw);
  if (!files.length) return undefined;
  const uploads = resolve(process.env.REMOTE_PI_HOME || homedir(), ".pi", "remote", "uploads");
  const key = sessionId?.replace(/[^A-Za-z0-9._-]/g, "");
  const session = join(uploads, !key || key === "." || key === ".." ? "unknown" : key);
  const stamp = new Date().toISOString().slice(0, 19).replace(/[-:]/g, "").replace("T", "-");
  const dir = join(session, `${stamp}-${randomUUID()}`);
  const created: string[] = [];
  const nextSuffix = new Map<string, number>();
  try {
    privateDirectory(uploads, created);
    privateDirectory(session, created);
    fs.mkdirSync(dir, { mode: 0o700 });
    created.push(dir);
    const refs = files.map((file) => {
      for (let attempt = 1; ; attempt++) {
        const name = uniqueName(file.name, nextSuffix);
        const path = join(dir, name);
        try {
          fs.writeFileSync(path, file.bytes, { flag: "wx", mode: 0o600 });
          return { path, name, mime: file.mime, size: file.bytes.length };
        } catch (error) {
          // The volume can fold more aliases than NFC + lowercase. Leave the
          // failed name reserved so uniqueName advances to the next suffix.
          if (attempt >= 100 || !(error instanceof Error && "code" in error && error.code === "EEXIST")) throw error;
        }
      }
    });
    return {
      files: refs,
      rollback: () => fs.rmSync(dir, { recursive: true, force: true }),
    };
  } catch (error) {
    // Only the fresh batch directory is ours exclusively. Never recursively
    // remove a shared parent: another process may already be using it.
    for (const path of created.reverse()) {
      if (path === dir) fs.rmSync(path, { recursive: true, force: true });
      else {
        try { fs.rmdirSync(path); } catch { /* no longer empty */ }
      }
    }
    throw error;
  }
}

export function appendAttachments(text: string, files: WireFileRef[]): string {
  if (!files.length) return text;
  const block = [HEADER, ...files.map((file) => PREFIX + JSON.stringify(file))].join("\n");
  return text ? `${text}\n\n${block}` : block;
}

function isAbsoluteReference(path: string): boolean {
  // win32.isAbsolute also accepts paths relative to the current drive.
  return path.startsWith("/") || /^[A-Za-z]:[\\/]/.test(path) || /^\\\\[^\\/]+\\[^\\/]+/.test(path);
}

export function parseAttachments(text: string): { text: string; files?: WireFileRef[] } {
  const start = text.lastIndexOf(HEADER + "\n");
  if (start < 0 || (start > 0 && text.slice(start - 2, start) !== "\n\n")) return { text };
  const files: WireFileRef[] = [];
  for (const line of text.slice(start + HEADER.length + 1).split("\n")) {
    if (!line.startsWith(PREFIX)) return { text };
    try {
      const { path, name, mime, size } = JSON.parse(line.slice(PREFIX.length));
      if (typeof path !== "string" || !isAbsoluteReference(path)
        || typeof name !== "string" || typeof mime !== "string"
        || !Number.isSafeInteger(size) || size < 0) return { text };
      files.push({ path, name, mime, size });
    } catch { return { text }; }
  }
  return { text: start === 0 ? "" : text.slice(0, start - 2), files };
}

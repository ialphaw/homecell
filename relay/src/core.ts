export type Role = "phone" | "client";

export const ROOM_RE = /^[A-Za-z0-9_-]{22}$/;
export const HASH_RE = /^[0-9a-f]{64}$/;
export const DEVICE_RE = /^[A-Za-z0-9_-]{1,64}$/;
export const IV_RE = /^[A-Za-z0-9]{16}$/;
export const WS_PATH = /^\/v1\/rooms\/([A-Za-z0-9_-]{22})\/ws$/;
export const TURN_PATH = /^\/v1\/rooms\/([A-Za-z0-9_-]{22})\/turn$/;
export const DIAG_PATH = /^\/v1\/rooms\/([A-Za-z0-9_-]{22})\/diag$/;
export const MAX_DIAG_BODY = 32 * 1024;
export const MAX_DIAG_ENTRIES = 200;
export const MAX_DIAG_UPLOADS_PER_ROLE = 30;
export const DIAG_RETENTION_MS = 35 * 24 * 60 * 60 * 1000;
/** A client that said it is in the foreground within this window gets no push (it rings in the app). */
export const FOREGROUND_MS = 15_000;
export const MAX_CT = 8192;
export const MAX_SIG = 16_384;
export const PUSH_ID_RE = /^[A-Za-z0-9_-]{1,32}$/;
export const NOTIFICATION_ID_RE = /^[A-Za-z0-9_-]{1,64}$/;

export async function sha256hex(s: string): Promise<string> {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s));
  return [...new Uint8Array(d)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

/** Constant-time comparison of two strings of any length. */
export function sameText(a: string, b: string): boolean {
  const x = new TextEncoder().encode(a), y = new TextEncoder().encode(b);
  let diff = x.length ^ y.length;
  for (let i = 0; i < Math.max(x.length, y.length); i++) diff |= (x[i] ?? 0) ^ (y[i] ?? 0);
  return diff === 0;
}

export function bearer(headers: Headers): string | null {
  const h = headers.get("Authorization");
  return h?.startsWith("Bearer ") ? h.slice(7) : null;
}

export interface RoomCreateBody {
  room: string;
  phoneHash: string;
  clientHash: string;
}

export function validateRoomCreateBody(body: unknown): RoomCreateBody | null {
  if (!body || typeof body !== "object" || Array.isArray(body)) return null;
  const { room, phoneHash, clientHash } = body as Record<string, unknown>;
  if (typeof room !== "string" || !ROOM_RE.test(room) || typeof phoneHash !== "string" || !HASH_RE.test(phoneHash) ||
      typeof clientHash !== "string" || !HASH_RE.test(clientHash)) return null;
  return { room, phoneHash, clientHash };
}

export interface DiagEntry {
  t: number;
  first: number;
  sev: "error" | "warn";
  code: string;
  msg: string;
  n: number;
}

export interface DiagBody {
  app: string;
  sent: number;
  entries: DiagEntry[];
}

export interface DiagUpload extends DiagBody {
  role: Role;
  received: number;
}

const DIAG_CODE_RE = /^[a-z][a-z0-9_]*\.[a-z][a-z0-9_]*$/;

export function validateDiagBody(body: unknown): DiagBody | null {
  if (!body || typeof body !== "object" || Array.isArray(body)) return null;
  const value = body as Record<string, unknown>;
  if (Object.keys(value).length !== 3 || typeof value.app !== "string" || value.app.length === 0 ||
      typeof value.sent !== "number" || !Number.isSafeInteger(value.sent) || value.sent < 0 ||
      !Array.isArray(value.entries) || value.entries.length > MAX_DIAG_ENTRIES) return null;

  const entries: DiagEntry[] = [];
  for (const raw of value.entries) {
    if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
    const entry = raw as Record<string, unknown>;
    if (Object.keys(entry).length !== 6 ||
        typeof entry.t !== "number" || !Number.isSafeInteger(entry.t) || entry.t < 0 ||
        typeof entry.first !== "number" || !Number.isSafeInteger(entry.first) || entry.first < 0 || entry.first > entry.t ||
        (entry.sev !== "error" && entry.sev !== "warn") ||
        typeof entry.code !== "string" || (entry.code !== "crash" && entry.code !== "hang" && !DIAG_CODE_RE.test(entry.code)) ||
        typeof entry.msg !== "string" || entry.msg.length > 200 ||
        typeof entry.n !== "number" || !Number.isSafeInteger(entry.n) || entry.n < 1) return null;
    entries.push({
      t: entry.t,
      first: entry.first,
      sev: entry.sev,
      code: entry.code,
      msg: entry.msg,
      n: entry.n,
    });
  }
  return { app: value.app, sent: value.sent, entries };
}

export interface BarkPushResult {
  id?: string;
  sent: boolean;
  status: number;
  reason?: "foreground" | "bad_request" | "network";
}

export async function sendBarkPush(
  m: Record<string, unknown>,
  clientForegroundAt: number,
  barkUrl?: string,
): Promise<BarkPushResult> {
  const { device, ct, iv, force, id, nid } = m;
  const isDelete = m.delete === true;
  const validId = id === undefined || (typeof id === "string" && PUSH_ID_RE.test(id));
  const validNid = nid === undefined || (typeof nid === "string" && NOTIFICATION_ID_RE.test(nid));
  const notificationId = typeof nid === "string" && NOTIFICATION_ID_RE.test(nid) ? nid : null;
  const withId = typeof id === "string" && PUSH_ID_RE.test(id) ? { id } : {};
  const result = (
    sent: boolean,
    status: number,
    reason?: BarkPushResult["reason"],
  ): BarkPushResult => ({ ...withId, sent, status, ...(reason ? { reason } : {}) });

  if (!validId || !validNid || (m.delete !== undefined && !isDelete) ||
      typeof device !== "string" || !DEVICE_RE.test(device) ||
      (isDelete && notificationId === null)) return result(false, 0, "bad_request");
  if (!isDelete && (typeof ct !== "string" || ct.length === 0 || ct.length > MAX_CT ||
      typeof iv !== "string" || !IV_RE.test(iv))) return result(false, 0, "bad_request");
  if (force !== true && Date.now() - clientForegroundAt < FOREGROUND_MS) return result(false, 0, "foreground");

  const base = (barkUrl || "https://api.day.app").replace(/\/+$/, "");
  const fields: Record<string, string> = isDelete
    ? { id: notificationId as string, delete: "1" }
    : { ...(notificationId === null ? {} : { id: notificationId }), ciphertext: ct as string, iv: iv as string };
  try {
    const response = await fetch(`${base}/${device}`, {
      method: "POST",
      headers: { "content-type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams(fields).toString(),
      signal: AbortSignal.timeout(10_000),
    });
    return result(response.ok, response.status);
  } catch {
    return result(false, 0, "network");
  }
}

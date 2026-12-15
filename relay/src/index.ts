// Tether relay: pairs one Android phone (role "phone") with one client (role "client") per room and forwards
// Tether's end-to-end encrypted byte stream between them. It never sees plaintext.
import { DurableObject } from "cloudflare:workers";

export interface Env {
  ROOMS: DurableObjectNamespace<Room>;
  ENROLL_TOKEN: string;
  BARK_URL?: string;
  TURN_KEY_ID?: string;
  TURN_KEY_TOKEN?: string;
}

type Role = "phone" | "client";
type RequestWithCf = Request & { cf?: { colo?: string } };
interface RoomRecord { phoneHash: string; clientHash: string; created: number }
interface Attachment { role: Role; fg: number }

const ROOM_RE = /^[A-Za-z0-9_-]{22}$/;
const HASH_RE = /^[0-9a-f]{64}$/;
const DEVICE_RE = /^[A-Za-z0-9_-]{1,64}$/;
const IV_RE = /^[A-Za-z0-9]{16}$/;
const WS_PATH = /^\/v1\/rooms\/([A-Za-z0-9_-]{22})\/ws$/;
const TURN_PATH = /^\/v1\/rooms\/([A-Za-z0-9_-]{22})\/turn$/;
/** A client that said it is in the foreground within this window gets no push (it rings in the app). */
export const FOREGROUND_MS = 15_000;
const MAX_CT = 8192;
const MAX_SIG = 16_384;
const PUSH_ID_RE = /^[A-Za-z0-9_-]{1,32}$/;
const NOTIFICATION_ID_RE = /^[A-Za-z0-9_-]{1,64}$/;

export async function sha256hex(s: string): Promise<string> {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s));
  return [...new Uint8Array(d)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

/** Constant-time comparison of two strings of any length. */
function sameText(a: string, b: string): boolean {
  const x = new TextEncoder().encode(a), y = new TextEncoder().encode(b);
  let diff = x.length ^ y.length;
  for (let i = 0; i < Math.max(x.length, y.length); i++) diff |= (x[i] ?? 0) ^ (y[i] ?? 0);
  return diff === 0;
}

function bearer(req: Request): string | null {
  const h = req.headers.get("Authorization");
  return h?.startsWith("Bearer ") ? h.slice(7) : null;
}

function json(status: number, body: unknown): Response {
  return new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });
}

function other(role: Role): Role { return role === "phone" ? "client" : "phone"; }

export default {
  async fetch(req: Request, env: Env): Promise<Response> {
    const url = new URL(req.url);
    if (url.pathname === "/v1/rooms") {
      if (req.method !== "POST") return json(405, { error: "method" });
      const token = bearer(req);
      if (!token || !env.ENROLL_TOKEN || !sameText(token, env.ENROLL_TOKEN)) return json(401, { error: "unauthorized" });
      let body: { room?: unknown; phoneHash?: unknown; clientHash?: unknown };
      try { body = await req.json(); } catch { return json(400, { error: "bad_json" }); }
      const { room, phoneHash, clientHash } = body;
      if (typeof room !== "string" || !ROOM_RE.test(room) || typeof phoneHash !== "string" || !HASH_RE.test(phoneHash) ||
          typeof clientHash !== "string" || !HASH_RE.test(clientHash)) return json(400, { error: "bad_shape" });
      const status = await env.ROOMS.get(env.ROOMS.idFromName(room)).create(phoneHash, clientHash);
      return json(status, status === 201 ? { room } : { error: "exists" });
    }
    const turn = url.pathname.match(TURN_PATH);
    if (turn) {
      if (req.method !== "POST") return json(405, { error: "method" });
      const role = url.searchParams.get("role");
      if (role !== "phone" && role !== "client") return json(400, { error: "bad_role" });
      if (!bearer(req)) return json(401, { error: "unauthorized" });
      return env.ROOMS.get(env.ROOMS.idFromName(turn[1])).fetch(req);
    }
    const m = url.pathname.match(WS_PATH);
    if (m) {
      if (req.method !== "GET" || req.headers.get("Upgrade")?.toLowerCase() !== "websocket") return json(426, { error: "upgrade_required" });
      const role = url.searchParams.get("role");
      if (role !== "phone" && role !== "client") return json(400, { error: "bad_role" });
      if (!bearer(req)) return json(401, { error: "unauthorized" });
      console.log(JSON.stringify({ ev: "enter", role, entry: (req as RequestWithCf).cf?.colo ?? null }));
      return env.ROOMS.get(env.ROOMS.idFromName(m[1])).fetch(req);
    }
    return json(404, { error: "not_found" });
  },
} satisfies ExportedHandler<Env>;

export class Room extends DurableObject<Env> {
  private colo: Promise<string | null> | undefined;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    // Keep-alive pings are answered without waking (or billing) the object.
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
  }

  async create(phoneHash: string, clientHash: string): Promise<number> {
    if (await this.ctx.storage.get<RoomRecord>("room")) return 409;
    await this.ctx.storage.put<RoomRecord>("room", { phoneHash, clientHash, created: Date.now() });
    return 201;
  }

  async fetch(req: Request): Promise<Response> {
    const url = new URL(req.url);
    const isTurn = TURN_PATH.test(url.pathname);
    if (isTurn && req.method !== "POST") return json(405, { error: "method" });
    const roleValue = url.searchParams.get("role");
    if (roleValue !== "phone" && roleValue !== "client") return json(400, { error: "bad_role" });
    const role: Role = roleValue;
    const rec = await this.ctx.storage.get<RoomRecord>("room");
    if (!rec) return json(404, { error: "no_room" });
    const hash = await sha256hex(bearer(req) ?? "");
    if (!sameText(hash, role === "phone" ? rec.phoneHash : rec.clientHash)) return json(401, { error: "unauthorized" });

    if (isTurn) {
      if (!this.env.TURN_KEY_ID || !this.env.TURN_KEY_TOKEN) return json(503, { error: "turn_unconfigured" });
      try {
        const response = await fetch(
          `https://rtc.live.cloudflare.com/v1/turn/keys/${this.env.TURN_KEY_ID}/credentials/generate-ice-servers`,
          {
            method: "POST",
            headers: {
              Authorization: `Bearer ${this.env.TURN_KEY_TOKEN}`,
              "content-type": "application/json",
            },
            body: JSON.stringify({ ttl: 7200 }),
            signal: AbortSignal.timeout(10_000),
          },
        );
        if (!response.ok) return json(502, { error: "turn_upstream" });
        return response;
      } catch {
        return json(502, { error: "turn_upstream" });
      }
    }

    const olds = this.open(role);
    for (const old of olds) old.close(4000, "replaced");
    console.log(JSON.stringify({ ev: "connect", role, replaced: olds.length, peerOpen: this.open(other(role)).length }));
    const pair = new WebSocketPair();
    const ws = pair[1];
    this.ctx.acceptWebSocket(ws, [role]);
    this.ctx.waitUntil(this.logWhere(req, role));
    ws.serializeAttachment({ role, fg: 0 } satisfies Attachment);
    const peer = this.open(other(role))[0];
    send(ws, { t: "peer", up: !!peer });
    if (peer) send(peer, { t: "peer", up: true });
    return new Response(null, { status: 101, webSocket: pair[0] });
  }

  private async logWhere(req: Request, role: Role): Promise<void> {
    this.colo ??= fetch("https://www.cloudflare.com/cdn-cgi/trace")
      .then(async (response) => {
        if (!response.ok) return null;
        const line = (await response.text()).split(/\r?\n/).find((value) => value.startsWith("colo="));
        return line?.slice(5) || null;
      })
      .catch(() => null);
    const doColo = await this.colo;
    console.log(JSON.stringify({
      ev: "where",
      role,
      entry: (req as RequestWithCf).cf?.colo ?? null,
      room: this.ctx.id.toString().slice(0, 8),
      doColo,
    }));
  }

  /** Sockets of a role that are still open and not being replaced. */
  private open(role: Role, except?: WebSocket): WebSocket[] {
    return this.ctx.getWebSockets(role).filter((s) => s !== except && s.readyState === WebSocket.READY_STATE_OPEN);
  }

  async webSocketMessage(ws: WebSocket, msg: string | ArrayBuffer): Promise<void> {
    if (ws.readyState !== WebSocket.READY_STATE_OPEN) return;
    const att = ws.deserializeAttachment() as Attachment;
    if (typeof msg !== "string") {
      const peer = this.open(other(att.role))[0];
      if (peer) peer.send(msg);
      else console.log(JSON.stringify({ ev: "drop", from: att.role, bytes: msg.byteLength }));
      return;
    }
    let m: Record<string, unknown>;
    try { m = JSON.parse(msg); } catch { return; }
    if (att.role === "client" && m.t === "fg") {
      ws.serializeAttachment({ ...att, fg: Date.now() } satisfies Attachment);
    } else if (att.role === "client" && m.t === "bg") {
      ws.serializeAttachment({ ...att, fg: 0 } satisfies Attachment);
    } else if (m.t === "sig") {
      if (msg.length <= MAX_SIG) {
        const peer = this.open(other(att.role))[0];
        if (peer) {
          try { peer.send(msg); } catch { /* closing */ }
        }
      }
    } else if (att.role === "phone" && m.t === "push") {
      this.ctx.waitUntil(this.replyPush(ws, m));
    }
  }

  private async replyPush(ws: WebSocket, m: Record<string, unknown>): Promise<void> {
    const result = await this.push(m);
    // Metadata only (never the ciphertext): lets a missed notification be traced.
    console.log(JSON.stringify({
      ev: "push", del: m.delete === true, force: m.force === true,
      sent: result.sent, status: result.status, reason: result.reason ?? null,
    }));
    if (ws.readyState === WebSocket.READY_STATE_OPEN) send(ws, { t: "pushed", ...result });
  }

  private async push(m: Record<string, unknown>): Promise<{
    id?: string;
    sent: boolean;
    status: number;
    reason?: "foreground" | "bad_request" | "network";
  }> {
    const { device, ct, iv, force, id, nid } = m;
    const isDelete = m.delete === true;
    const validId = id === undefined || (typeof id === "string" && PUSH_ID_RE.test(id));
    const validNid = nid === undefined || (typeof nid === "string" && NOTIFICATION_ID_RE.test(nid));
    const notificationId = typeof nid === "string" && NOTIFICATION_ID_RE.test(nid) ? nid : null;
    const withId = typeof id === "string" && PUSH_ID_RE.test(id) ? { id } : {};
    const result = (
      sent: boolean,
      status: number,
      reason?: "foreground" | "bad_request" | "network",
    ) => ({ ...withId, sent, status, ...(reason ? { reason } : {}) });

    if (!validId || !validNid || (m.delete !== undefined && !isDelete) ||
        typeof device !== "string" || !DEVICE_RE.test(device) ||
        (isDelete && notificationId === null)) return result(false, 0, "bad_request");
    if (!isDelete && (typeof ct !== "string" || ct.length === 0 || ct.length > MAX_CT ||
        typeof iv !== "string" || !IV_RE.test(iv))) return result(false, 0, "bad_request");
    const client = this.open("client")[0];
    const fg = client ? (client.deserializeAttachment() as Attachment).fg : 0;
    if (force !== true && Date.now() - fg < FOREGROUND_MS) return result(false, 0, "foreground");
    const base = (this.env.BARK_URL || "https://api.day.app").replace(/\/+$/, "");
    try {
      const fields: Record<string, string> = isDelete
        ? { id: notificationId!, delete: "1" }
        : { ...(notificationId === null ? {} : { id: notificationId }), ciphertext: ct as string, iv: iv as string };
      const r = await fetch(`${base}/${device}`, {
        method: "POST",
        headers: { "content-type": "application/x-www-form-urlencoded" },
        body: new URLSearchParams(fields).toString(),
        signal: AbortSignal.timeout(10_000),
      });
      return result(r.ok, r.status);
    } catch {
      return result(false, 0, "network");
    }
  }

  async webSocketClose(ws: WebSocket, code: number): Promise<void> {
    this.gone(ws);
    try { ws.close(code === 1005 || code === 1006 ? 1000 : code, "bye"); } catch { /* already closed */ }
  }

  async webSocketError(ws: WebSocket): Promise<void> {
    this.gone(ws);
  }

  /** A socket ended: tell the other side, unless a newer socket already took this role. */
  private gone(ws: WebSocket): void {
    const { role } = ws.deserializeAttachment() as Attachment;
    if (this.open(role, ws).length > 0) return;
    const peer = this.open(other(role))[0];
    if (peer) send(peer, { t: "peer", up: false });
  }
}

function send(ws: WebSocket, m: unknown): void {
  try { ws.send(JSON.stringify(m)); } catch { /* closing */ }
}

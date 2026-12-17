// Tether relay: pairs one Android phone (role "phone") with one client (role "client") per room and forwards
// Tether's end-to-end encrypted byte stream between them. It never sees plaintext.
import { DurableObject } from "cloudflare:workers";
import {
  bearer,
  DIAG_PATH,
  DIAG_RETENTION_MS,
  MAX_DIAG_BODY,
  MAX_DIAG_UPLOADS_PER_ROLE,
  MAX_SIG,
  sameText,
  sendBarkPush,
  sha256hex,
  TURN_PATH,
  validateDiagBody,
  validateRoomCreateBody,
  WS_PATH,
  type DiagBody,
  type DiagUpload,
  type Role,
} from "./core";

export { sha256hex };

export interface Env {
  ROOMS: DurableObjectNamespace<Room>;
  ENROLL_TOKEN: string;
  BARK_URL?: string;
  TURN_KEY_ID?: string;
  TURN_KEY_TOKEN?: string;
}

type RequestWithCf = Request & { cf?: { colo?: string } };
interface RoomRecord { phoneHash: string; clientHash: string; created: number }
interface Attachment { role: Role; fg: number }

function json(status: number, body: unknown): Response {
  return new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });
}

function other(role: Role): Role { return role === "phone" ? "client" : "phone"; }

async function readJsonLimited(req: Request, limit: number): Promise<unknown> {
  const reader = req.body?.getReader();
  if (!reader) throw new SyntaxError("empty body");
  const chunks: Uint8Array[] = [];
  let size = 0;
  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    size += value.byteLength;
    if (size > limit) {
      await reader.cancel().catch(() => {});
      throw new RangeError("request body too large");
    }
    chunks.push(value);
  }
  const bytes = new Uint8Array(size);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return JSON.parse(new TextDecoder().decode(bytes)) as unknown;
}

export default {
  async fetch(req: Request, env: Env): Promise<Response> {
    const url = new URL(req.url);
    if (url.pathname === "/v1/rooms") {
      if (req.method !== "POST") return json(405, { error: "method" });
      const token = bearer(req.headers);
      if (!token || !env.ENROLL_TOKEN || !sameText(token, env.ENROLL_TOKEN)) return json(401, { error: "unauthorized" });
      let body: unknown;
      try { body = await req.json(); } catch { return json(400, { error: "bad_json" }); }
      const roomCreate = validateRoomCreateBody(body);
      if (!roomCreate) return json(400, { error: "bad_shape" });
      const status = await env.ROOMS.get(env.ROOMS.idFromName(roomCreate.room))
        .create(roomCreate.phoneHash, roomCreate.clientHash);
      return json(status, status === 201 ? { room: roomCreate.room } : { error: "exists" });
    }
    const diag = url.pathname.match(DIAG_PATH);
    if (diag) {
      if (req.method === "GET") {
        const token = bearer(req.headers);
        if (!token || !env.ENROLL_TOKEN || !sameText(token, env.ENROLL_TOKEN)) return json(401, { error: "unauthorized" });
        const uploads = await env.ROOMS.get(env.ROOMS.idFromName(diag[1])).readDiagnostics();
        return uploads === null ? json(404, { error: "no_room" }) : json(200, { uploads });
      }
      if (req.method !== "POST") return json(405, { error: "method" });
      const role = url.searchParams.get("role");
      if (role !== "phone" && role !== "client") return json(400, { error: "bad_role" });
      if (!bearer(req.headers)) return json(401, { error: "unauthorized" });
      return env.ROOMS.get(env.ROOMS.idFromName(diag[1])).fetch(req);
    }
    const turn = url.pathname.match(TURN_PATH);
    if (turn) {
      if (req.method !== "POST") return json(405, { error: "method" });
      const role = url.searchParams.get("role");
      if (role !== "phone" && role !== "client") return json(400, { error: "bad_role" });
      if (!bearer(req.headers)) return json(401, { error: "unauthorized" });
      return env.ROOMS.get(env.ROOMS.idFromName(turn[1])).fetch(req);
    }
    const m = url.pathname.match(WS_PATH);
    if (m) {
      if (req.method !== "GET" || req.headers.get("Upgrade")?.toLowerCase() !== "websocket") return json(426, { error: "upgrade_required" });
      const role = url.searchParams.get("role");
      if (role !== "phone" && role !== "client") return json(400, { error: "bad_role" });
      if (!bearer(req.headers)) return json(401, { error: "unauthorized" });
      console.log(JSON.stringify({ ev: "enter", role, entry: (req as RequestWithCf).cf?.colo ?? null }));
      return env.ROOMS.get(env.ROOMS.idFromName(m[1])).fetch(req);
    }
    return json(404, { error: "not_found" });
  },
} satisfies ExportedHandler<Env>;

export class Room extends DurableObject<Env> {
  private colo: Promise<string | null> | undefined;
  private diagWrite = Promise.resolve();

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

  async readDiagnostics(): Promise<DiagUpload[] | null> {
    if (!await this.ctx.storage.get<RoomRecord>("room")) return null;
    const records = await this.ctx.storage.list<DiagUpload>({ prefix: "diag:" });
    return [...records.values()].sort((a, b) => b.received - a.received);
  }

  async storeDiagnostics(role: Role, body: DiagBody): Promise<void> {
    const operation = this.diagWrite.then(async () => {
      const now = Date.now();
      const records = await this.ctx.storage.list<DiagUpload>({ prefix: "diag:" });
      const retained: [string, DiagUpload][] = [];
      for (const [key, upload] of records) {
        if (upload.received < now - DIAG_RETENTION_MS) await this.ctx.storage.delete(key);
        else retained.push([key, upload]);
      }

      const newest = retained.reduce((latest, [, upload]) => Math.max(latest, upload.received), 0);
      const received = Math.max(now, newest + 1);
      const next: DiagUpload = { ...body, role, received };
      const key = `diag:${role}:${received}`;
      await this.ctx.storage.put(key, next);
      const uploadsForRole = [...retained, [key, next] as [string, DiagUpload]]
        .filter(([, upload]) => upload.role === role)
        .sort((a, b) => b[1].received - a[1].received);
      for (const [oldKey] of uploadsForRole.slice(MAX_DIAG_UPLOADS_PER_ROLE)) {
        await this.ctx.storage.delete(oldKey);
      }
    });
    this.diagWrite = operation.catch(() => {});
    await operation;
  }

  async fetch(req: Request): Promise<Response> {
    const url = new URL(req.url);
    const isDiag = DIAG_PATH.test(url.pathname);
    const isTurn = TURN_PATH.test(url.pathname);
    if ((isDiag || isTurn) && req.method !== "POST") return json(405, { error: "method" });
    const roleValue = url.searchParams.get("role");
    if (roleValue !== "phone" && roleValue !== "client") return json(400, { error: "bad_role" });
    const role: Role = roleValue;
    const rec = await this.ctx.storage.get<RoomRecord>("room");
    if (!rec) return json(404, { error: "no_room" });
    const hash = await sha256hex(bearer(req.headers) ?? "");
    if (!sameText(hash, role === "phone" ? rec.phoneHash : rec.clientHash)) return json(401, { error: "unauthorized" });

    if (isDiag) {
      let raw: unknown;
      try {
        raw = await readJsonLimited(req, MAX_DIAG_BODY);
      } catch (error) {
        return error instanceof RangeError ? json(413, { error: "too_large" }) : json(400, { error: "bad_json" });
      }
      const body = validateDiagBody(raw);
      if (!body) return json(400, { error: "bad_shape" });
      await this.storeDiagnostics(role, body);
      console.log(JSON.stringify({ ev: "diag", role, entries: body.entries.length }));
      return new Response(null, { status: 204 });
    }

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
    const client = this.open("client")[0];
    const fg = client ? (client.deserializeAttachment() as Attachment).fg : 0;
    const result = await sendBarkPush(m, fg, this.env.BARK_URL);
    // Metadata only (never the ciphertext): lets a missed notification be traced.
    console.log(JSON.stringify({
      ev: "push", del: m.delete === true, force: m.force === true,
      sent: result.sent, status: result.status, reason: result.reason ?? null,
    }));
    if (ws.readyState === WebSocket.READY_STATE_OPEN) send(ws, { t: "pushed", ...result });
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

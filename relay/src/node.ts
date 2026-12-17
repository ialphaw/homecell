import { createHmac, randomUUID } from "node:crypto";
import { existsSync, readFileSync, realpathSync } from "node:fs";
import { mkdir, rename, rm, writeFile } from "node:fs/promises";
import type { IncomingMessage, ServerResponse } from "node:http";
import { createServer as createHttpsServer, type Server as HttpsServer } from "node:https";
import { dirname, join, resolve } from "node:path";
import process from "node:process";
import type { Duplex } from "node:stream";
import { pathToFileURL } from "node:url";
import { WebSocket, WebSocketServer, type RawData } from "ws";
import {
  bearer,
  DIAG_PATH,
  DIAG_RETENTION_MS,
  HASH_RE,
  MAX_DIAG_BODY,
  MAX_DIAG_UPLOADS_PER_ROLE,
  MAX_SIG,
  ROOM_RE,
  sameText,
  sendBarkPush,
  sha256hex,
  TURN_PATH,
  type DiagBody,
  type DiagUpload,
  type Role,
  validateDiagBody,
  validateRoomCreateBody,
  WS_PATH,
} from "./core";

interface RoomRecord { phoneHash: string; clientHash: string; created: number }
interface SocketContext { role: Role; fg: number }
type RoomSockets = Partial<Record<Role, WebSocket>>;
type EventLogger = (line: string) => void;

export interface NodeRelayConfig {
  key: string | Buffer;
  cert: string | Buffer;
  enrollToken: string;
  turnSecret?: string;
  publicHost?: string;
  dataDir: string;
  barkUrl?: string;
}

function json(res: ServerResponse, status: number, body: unknown): void {
  const encoded = JSON.stringify(body);
  res.writeHead(status, {
    "content-type": "application/json",
    "content-length": Buffer.byteLength(encoded),
  });
  res.end(encoded);
}

function requestBearer(req: IncomingMessage): string | null {
  const authorization = req.headers.authorization;
  return bearer(new Headers(authorization ? { authorization } : undefined));
}

function loadDiagUploads(path: string): DiagUpload[] {
  if (!existsSync(path)) return [];
  const stored: unknown = JSON.parse(readFileSync(path, "utf8"));
  if (!stored || typeof stored !== "object" || Array.isArray(stored) ||
      !Array.isArray((stored as { uploads?: unknown }).uploads)) throw new Error("diagnostics file must contain an uploads array");
  return (stored as { uploads: DiagUpload[] }).uploads;
}

function loadRooms(path: string): Map<string, RoomRecord> {
  if (!existsSync(path)) return new Map();
  const stored: unknown = JSON.parse(readFileSync(path, "utf8"));
  if (!stored || typeof stored !== "object" || Array.isArray(stored)) throw new Error("rooms.json must contain a room map");
  const rooms = new Map<string, RoomRecord>();
  for (const [room, value] of Object.entries(stored)) {
    if (!ROOM_RE.test(room) || !value || typeof value !== "object") throw new Error("rooms.json contains an invalid room");
    const record = value as Partial<RoomRecord>;
    if (typeof record.phoneHash !== "string" || !HASH_RE.test(record.phoneHash) ||
        typeof record.clientHash !== "string" || !HASH_RE.test(record.clientHash) ||
        typeof record.created !== "number") throw new Error("rooms.json contains an invalid room");
    rooms.set(room, { phoneHash: record.phoneHash, clientHash: record.clientHash, created: record.created });
  }
  return rooms;
}

function rawBuffer(data: RawData): Buffer {
  if (Buffer.isBuffer(data)) return data as Buffer;
  if (data instanceof ArrayBuffer) return Buffer.from(data);
  return Buffer.concat(data as Buffer[]);
}

function publicHost(config: NodeRelayConfig, req: IncomingMessage): string {
  if (config.publicHost) return config.publicHost;
  return (req.headers.host ?? "localhost").replace(/:\d+$/, "");
}

export function createRelayServer(config: NodeRelayConfig, log: EventLogger = (line) => console.log(line)): HttpsServer {
  const roomFile = join(config.dataDir, "rooms.json");
  const rooms = loadRooms(roomFile);
  const peers = new Map<string, RoomSockets>();
  const contexts = new WeakMap<WebSocket, SocketContext>();
  let persistence = Promise.resolve();

  function record(event: Record<string, unknown>): void {
    log(JSON.stringify(event));
  }

  function saveRooms(): Promise<void> {
    const content = `${JSON.stringify(Object.fromEntries(rooms), null, 2)}\n`;
    return queuePersistence(async () => {
      await mkdir(config.dataDir, { recursive: true, mode: 0o700 });
      await atomicWrite(roomFile, content);
    });
  }

  async function readJson(req: IncomingMessage, limit = 64 * 1024): Promise<unknown> {
    const chunks: Buffer[] = [];
    let size = 0;
    for await (const chunk of req) {
      const bytes = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
      size += bytes.length;
      if (size > limit) {
        req.resume();
        throw new RangeError("request body too large");
      }
      chunks.push(bytes);
    }
    return JSON.parse(Buffer.concat(chunks).toString("utf8"));
  }

  async function atomicWrite(path: string, content: string): Promise<void> {
    await mkdir(dirname(path), { recursive: true, mode: 0o700 });
    const temporary = `${path}.${randomUUID()}.tmp`;
    try {
      await writeFile(temporary, content, { encoding: "utf8", mode: 0o600 });
      await rename(temporary, path);
    } catch (error) {
      await rm(temporary, { force: true });
      throw error;
    }
  }

  function queuePersistence(operation: () => Promise<void>): Promise<void> {
    const queued = persistence.then(operation);
    persistence = queued.catch(() => {});
    return queued;
  }

  function saveDiag(room: string, role: Role, body: DiagBody): Promise<void> {
    return queuePersistence(async () => {
      const path = join(config.dataDir, "diag", `${room}.json`);
      const now = Date.now();
      const retained = loadDiagUploads(path).filter((upload) => upload.received >= now - DIAG_RETENTION_MS);
      const newest = retained.reduce((latest, upload) => Math.max(latest, upload.received), 0);
      const next: DiagUpload = { ...body, role, received: Math.max(now, newest + 1) };
      const recentForRole = [...retained.filter((upload) => upload.role === role), next]
        .sort((a, b) => b.received - a.received)
        .slice(0, MAX_DIAG_UPLOADS_PER_ROLE);
      const uploads = [...retained.filter((upload) => upload.role !== role), ...recentForRole]
        .sort((a, b) => b.received - a.received);
      await atomicWrite(path, `${JSON.stringify({ uploads }, null, 2)}\n`);
    });
  }

  async function handleHttp(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const url = new URL(req.url ?? "/", `https://${req.headers.host ?? "localhost"}`);
    if (url.pathname === "/v1/rooms") {
      if (req.method !== "POST") return json(res, 405, { error: "method" });
      const token = requestBearer(req);
      if (!token || !config.enrollToken || !sameText(token, config.enrollToken)) {
        return json(res, 401, { error: "unauthorized" });
      }
      let body: unknown;
      try { body = await readJson(req); } catch { return json(res, 400, { error: "bad_json" }); }
      const roomCreate = validateRoomCreateBody(body);
      if (!roomCreate) return json(res, 400, { error: "bad_shape" });
      if (rooms.has(roomCreate.room)) return json(res, 409, { error: "exists" });
      rooms.set(roomCreate.room, {
        phoneHash: roomCreate.phoneHash,
        clientHash: roomCreate.clientHash,
        created: Date.now(),
      });
      try {
        await saveRooms();
      } catch {
        rooms.delete(roomCreate.room);
        return json(res, 500, { error: "storage" });
      }
      return json(res, 201, { room: roomCreate.room });
    }

    const diag = url.pathname.match(DIAG_PATH);
    if (diag) {
      if (req.method === "GET") {
        const token = requestBearer(req);
        if (!token || !config.enrollToken || !sameText(token, config.enrollToken)) {
          return json(res, 401, { error: "unauthorized" });
        }
        if (!rooms.has(diag[1])) return json(res, 404, { error: "no_room" });
        await persistence;
        try {
          const uploads = loadDiagUploads(join(config.dataDir, "diag", `${diag[1]}.json`))
            .sort((a, b) => b.received - a.received);
          return json(res, 200, { uploads });
        } catch {
          return json(res, 500, { error: "storage" });
        }
      }
      if (req.method !== "POST") return json(res, 405, { error: "method" });
      const roleValue = url.searchParams.get("role");
      if (roleValue !== "phone" && roleValue !== "client") return json(res, 400, { error: "bad_role" });
      const token = requestBearer(req);
      if (!token) return json(res, 401, { error: "unauthorized" });
      const room = rooms.get(diag[1]);
      if (!room) return json(res, 404, { error: "no_room" });
      const role: Role = roleValue;
      const expected = role === "phone" ? room.phoneHash : room.clientHash;
      if (!sameText(await sha256hex(token), expected)) return json(res, 401, { error: "unauthorized" });

      let raw: unknown;
      try {
        raw = await readJson(req, MAX_DIAG_BODY);
      } catch (error) {
        return error instanceof RangeError ? json(res, 413, { error: "too_large" }) : json(res, 400, { error: "bad_json" });
      }
      const body = validateDiagBody(raw);
      if (!body) return json(res, 400, { error: "bad_shape" });
      try {
        await saveDiag(diag[1], role, body);
      } catch {
        return json(res, 500, { error: "storage" });
      }
      record({ ev: "diag", role, entries: body.entries.length });
      res.writeHead(204).end();
      return;
    }

    const turn = url.pathname.match(TURN_PATH);
    if (turn) {
      if (req.method !== "POST") return json(res, 405, { error: "method" });
      const roleValue = url.searchParams.get("role");
      if (roleValue !== "phone" && roleValue !== "client") return json(res, 400, { error: "bad_role" });
      const token = requestBearer(req);
      if (!token) return json(res, 401, { error: "unauthorized" });
      const room = rooms.get(turn[1]);
      if (!room) return json(res, 404, { error: "no_room" });
      const role: Role = roleValue;
      const expected = role === "phone" ? room.phoneHash : room.clientHash;
      if (!sameText(await sha256hex(token), expected)) return json(res, 401, { error: "unauthorized" });
      if (!config.turnSecret) return json(res, 503, { error: "turn_unconfigured" });
      const username = `${Math.floor(Date.now() / 1000) + 7200}:${turn[1]}-${role}`;
      const credential = createHmac("sha1", config.turnSecret).update(username).digest("base64");
      const host = publicHost(config, req);
      return json(res, 200, {
        iceServers: [{
          urls: [
            `stun:${host}:3478`,
            `turn:${host}:3478?transport=udp`,
            `turn:${host}:3478?transport=tcp`,
          ],
          username,
          credential,
        }],
      });
    }

    if (WS_PATH.test(url.pathname)) return json(res, 426, { error: "upgrade_required" });
    return json(res, 404, { error: "not_found" });
  }

  const webSockets = new WebSocketServer({ noServer: true, maxPayload: 64 * 1024 });

  function openPeer(room: string, role: Role): WebSocket | undefined {
    const peer = peers.get(room)?.[role];
    return peer?.readyState === WebSocket.OPEN ? peer : undefined;
  }

  function sendJson(ws: WebSocket, message: unknown): void {
    if (ws.readyState !== WebSocket.OPEN) return;
    try { ws.send(JSON.stringify(message)); } catch { /* closing */ }
  }

  function finishSocket(ws: WebSocket, room: string): void {
    const context = contexts.get(ws);
    if (!context) return;
    const roomPeers = peers.get(room);
    if (!roomPeers || roomPeers[context.role] !== ws) return;
    delete roomPeers[context.role];
    const peer = openPeer(room, context.role === "phone" ? "client" : "phone");
    if (peer) sendJson(peer, { t: "peer", up: false });
    if (!roomPeers.phone && !roomPeers.client) peers.delete(room);
  }

  function handleMessage(ws: WebSocket, room: string, data: RawData, isBinary: boolean): void {
    if (ws.readyState !== WebSocket.OPEN) return;
    const context = contexts.get(ws);
    if (!context) return;
    if (isBinary) {
      const bytes = rawBuffer(data);
      const peer = openPeer(room, context.role === "phone" ? "client" : "phone");
      if (peer) {
        try { peer.send(bytes, { binary: true }); } catch { /* closing */ }
      } else {
        record({ ev: "drop", from: context.role, bytes: bytes.byteLength });
      }
      return;
    }

    const text = rawBuffer(data).toString("utf8");
    if (text === "ping") {
      try { ws.send("pong"); } catch { /* closing */ }
      return;
    }
    let value: unknown;
    try { value = JSON.parse(text); } catch { return; }
    if (!value || typeof value !== "object" || Array.isArray(value)) return;
    const message = value as Record<string, unknown>;
    if (context.role === "client" && message.t === "fg") {
      context.fg = Date.now();
    } else if (context.role === "client" && message.t === "bg") {
      context.fg = 0;
    } else if (message.t === "sig") {
      if (text.length <= MAX_SIG) {
        const peer = openPeer(room, context.role === "phone" ? "client" : "phone");
        if (peer) {
          try { peer.send(text); } catch { /* closing */ }
        }
      }
    } else if (context.role === "phone" && message.t === "push") {
      void replyPush(ws, room, message);
    }
  }

  async function replyPush(ws: WebSocket, room: string, message: Record<string, unknown>): Promise<void> {
    const client = openPeer(room, "client");
    const clientForegroundAt = client ? contexts.get(client)?.fg ?? 0 : 0;
    const result = await sendBarkPush(message, clientForegroundAt, config.barkUrl);
    record({
      ev: "push",
      del: message.delete === true,
      force: message.force === true,
      sent: result.sent,
      status: result.status,
      reason: result.reason ?? null,
    });
    if (ws.readyState === WebSocket.OPEN) sendJson(ws, { t: "pushed", ...result });
  }

  function rejectUpgrade(socket: Duplex, status: number, error: string): void {
    const messages: Record<number, string> = {
      400: "Bad Request",
      401: "Unauthorized",
      404: "Not Found",
      426: "Upgrade Required",
    };
    const body = JSON.stringify({ error });
    socket.end(
      `HTTP/1.1 ${status} ${messages[status] ?? "Error"}\r\n` +
      "Connection: close\r\n" +
      "Content-Type: application/json\r\n" +
      `Content-Length: ${Buffer.byteLength(body)}\r\n\r\n${body}`,
    );
  }

  const server = createHttpsServer({ key: config.key, cert: config.cert }, (req, res) => {
    void handleHttp(req, res).catch(() => {
      if (!res.headersSent) json(res, 500, { error: "internal" });
      else res.destroy();
    });
  });

  server.on("upgrade", (req, socket, head) => {
    let url: URL;
    try { url = new URL(req.url ?? "/", `https://${req.headers.host ?? "localhost"}`); }
    catch { return rejectUpgrade(socket, 400, "bad_url"); }
    const match = url.pathname.match(WS_PATH);
    if (!match) return rejectUpgrade(socket, 404, "not_found");
    if (req.method !== "GET" || req.headers.upgrade?.toLowerCase() !== "websocket") {
      return rejectUpgrade(socket, 426, "upgrade_required");
    }
    const roleValue = url.searchParams.get("role");
    if (roleValue !== "phone" && roleValue !== "client") return rejectUpgrade(socket, 400, "bad_role");
    const token = requestBearer(req);
    if (!token) return rejectUpgrade(socket, 401, "unauthorized");
    record({ ev: "enter", room: match[1], role: roleValue });
    const auth = { room: match[1], role: roleValue as Role };
    const room = rooms.get(auth.room);
    if (!room) return rejectUpgrade(socket, 404, "no_room");
    const expected = auth.role === "phone" ? room.phoneHash : room.clientHash;
    void sha256hex(token).then((hash) => {
      if (socket.destroyed) return;
      if (!sameText(hash, expected)) return rejectUpgrade(socket, 401, "unauthorized");
      webSockets.handleUpgrade(req, socket, head, (ws) => {
        const roomPeers = peers.get(auth.room) ?? {};
        peers.set(auth.room, roomPeers);
        const old = roomPeers[auth.role];
        const replaced = old?.readyState === WebSocket.OPEN ? 1 : 0;
        if (replaced && old) old.close(4000, "replaced");
        const peer = openPeer(auth.room, auth.role === "phone" ? "client" : "phone");
        const context: SocketContext = { role: auth.role, fg: 0 };
        roomPeers[auth.role] = ws;
        contexts.set(ws, context);
        record({ ev: "connect", room: auth.room, role: auth.role, replaced, peerOpen: !!peer });
        sendJson(ws, { t: "peer", up: !!peer });
        if (peer) sendJson(peer, { t: "peer", up: true });
        ws.on("message", (data, isBinary) => handleMessage(ws, auth.room, data, isBinary));
        ws.on("close", () => finishSocket(ws, auth.room));
        ws.on("error", () => finishSocket(ws, auth.room));
        ws.on("pong", () => alive.set(ws, true));
        alive.set(ws, true);
      });
    }).catch(() => rejectUpgrade(socket, 401, "unauthorized"));
  });

  const alive = new WeakMap<WebSocket, boolean>();
  const heartbeat = setInterval(() => {
    for (const ws of webSockets.clients) {
      if (ws.readyState !== WebSocket.OPEN) continue;
      if (alive.get(ws) === false) {
        ws.terminate();
        continue;
      }
      alive.set(ws, false);
      try { ws.ping(); } catch { ws.terminate(); }
    }
  }, 20_000);
  heartbeat.unref();
  server.once("close", () => {
    clearInterval(heartbeat);
    webSockets.close();
  });
  return server;
}

function startFromEnvironment(): void {
  const tlsKey = process.env.TLS_KEY;
  const tlsCert = process.env.TLS_CERT;
  if (!tlsKey || !tlsCert) throw new Error("TLS_KEY and TLS_CERT must name TLS files");
  const server = createRelayServer({
    key: readFileSync(tlsKey),
    cert: readFileSync(tlsCert),
    enrollToken: process.env.ENROLL_TOKEN ?? "",
    turnSecret: process.env.TURN_SECRET,
    publicHost: process.env.PUBLIC_HOST,
    dataDir: resolve(process.env.DATA_DIR ?? "./data"),
    barkUrl: process.env.BARK_URL,
  });
  const port = Number(process.env.PORT ?? "443");
  if (!Number.isInteger(port) || port < 0 || port > 65_535) throw new Error("PORT must be a valid TCP port");
  server.listen(port, "0.0.0.0");
}

if (process.argv[1] && import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href) startFromEnvironment();

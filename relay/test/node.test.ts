import { createHash, createHmac } from "node:crypto";
import { execFileSync } from "node:child_process";
import { once } from "node:events";
import { createServer as createHttpServer, type Server as HttpServer } from "node:http";
import { readFileSync, mkdtempSync, rmSync } from "node:fs";
import { request as httpsRequest, type Server as HttpsServer } from "node:https";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { WebSocket } from "ws";
import { createRelayServer } from "../src/node";

const ENROLL = "test-enroll-token";
const PHONE = "phone-secret";
const CLIENT = "client-secret";
const TURN_SECRET = "turn-test-secret";
const ROOM_HOST = "relay.example.test";

type Json = Record<string, unknown>;
interface ApiResponse { status: number; body: string }
interface SocketState {
  ws: WebSocket;
  texts: string[];
  binaries: Buffer[];
  close: { code: number; reason: string } | null;
}

let root = "";
let key = "";
let cert = "";
let barkServer: HttpServer;
let barkUrl = "";
let barkRequests: { path: string; body: string }[] = [];
let server: HttpsServer | undefined;
let port = 0;
let dataDir = "";
let sockets: SocketState[] = [];
let events: Json[] = [];
let roomSequence = 0;

async function until(socket: SocketState, condition: () => boolean): Promise<void> {
  while (!condition()) await once(socket.ws, "message");
}

function jsonFrames(socket: SocketState): Json[] {
  return socket.texts.flatMap((text) => {
    try {
      const value: unknown = JSON.parse(text);
      return value && typeof value === "object" && !Array.isArray(value) ? [value as Json] : [];
    } catch {
      return [];
    }
  });
}

function nextRoom(): string {
  roomSequence += 1;
  return `n${String(roomSequence).padStart(21, "0")}`;
}

function request(path: string, options: { method?: string; token?: string; body?: string } = {}): Promise<ApiResponse> {
  return new Promise((resolve, reject) => {
    const headers: Record<string, string> = {};
    if (options.token !== undefined) headers.authorization = `Bearer ${options.token}`;
    if (options.body !== undefined) headers["content-type"] = "application/json";
    const req = httpsRequest({
      hostname: "127.0.0.1",
      port,
      path,
      method: options.method ?? "GET",
      headers,
      rejectUnauthorized: false,
    }, (res) => {
      const chunks: Buffer[] = [];
      res.on("data", (chunk: Buffer) => chunks.push(chunk));
      res.on("end", () => resolve({ status: res.statusCode ?? 0, body: Buffer.concat(chunks).toString("utf8") }));
    });
    req.on("error", reject);
    req.end(options.body);
  });
}

async function createRoom(room = nextRoom()): Promise<string> {
  const response = await request("/v1/rooms", {
    method: "POST",
    token: ENROLL,
    body: JSON.stringify({
      room,
      phoneHash: await sha256(PHONE),
      clientHash: await sha256(CLIENT),
    }),
  });
  expect(response.status).toBe(201);
  expect(JSON.parse(response.body)).toEqual({ room });
  return room;
}

const DIAG_ENTRY = { t: 1_797_000_000_000, first: 1_797_000_000_000, sev: "error", code: "relay.connect_failed", msg: "relay failed", n: 2 };
const DIAG_BODY = { app: "Homecell Android 1.3.8 (42)", sent: 1_797_000_000_000, entries: [DIAG_ENTRY] };

function postDiag(room: string, role = "phone", token = PHONE, body: unknown = DIAG_BODY): Promise<ApiResponse> {
  return request(`/v1/rooms/${room}/diag?role=${role}`, { method: "POST", token, body: JSON.stringify(body) });
}

function getDiag(room: string, token = ENROLL): Promise<ApiResponse> {
  return request(`/v1/rooms/${room}/diag`, { token });
}

function sha256(value: string): string {
  return createHash("sha256").update(value).digest("hex");
}

function connect(room: string, role: "phone" | "client", secret: string): Promise<SocketState> {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(`wss://127.0.0.1:${port}/v1/rooms/${room}/ws?role=${role}`, {
      headers: { authorization: `Bearer ${secret}` },
      rejectUnauthorized: false,
    });
    const state: SocketState = { ws, texts: [], binaries: [], close: null };
    sockets.push(state);
    ws.on("message", (data, isBinary) => {
      if (isBinary) state.binaries.push(Buffer.from(data as Buffer));
      else state.texts.push(data.toString());
    });
    ws.on("close", (code, reason) => {
      state.close = { code, reason: reason.toString() };
    });
    let opened = false;
    ws.once("open", () => {
      opened = true;
      resolve(state);
    });
    ws.on("error", (error) => {
      if (!opened) reject(error);
    });
  });
}

async function expectUpgradeStatus(room: string, role: "phone" | "client", secret: string): Promise<number> {
  const ws = new WebSocket(`wss://127.0.0.1:${port}/v1/rooms/${room}/ws?role=${role}`, {
    headers: { authorization: `Bearer ${secret}` },
    rejectUnauthorized: false,
  });
  ws.on("error", () => {});
  const [, response] = await once(ws, "unexpected-response");
  const status = response.statusCode ?? 0;
  response.resume();
  ws.terminate();
  return status;
}

async function listen(target: HttpsServer): Promise<number> {
  const listening = once(target, "listening");
  target.listen(0, "127.0.0.1");
  await listening;
  const address = target.address();
  if (!address || typeof address === "string") throw new Error("relay did not bind a TCP port");
  return address.port;
}

async function closeSocket(state: SocketState): Promise<void> {
  const ws = state.ws;
  if (ws.readyState === WebSocket.CLOSED) return;
  const closed = once(ws, "close");
  if (ws.readyState === WebSocket.OPEN) ws.close(1000, "test cleanup");
  else if (ws.readyState === WebSocket.CONNECTING) ws.terminate();
  await closed;
}

beforeAll(async () => {
  root = mkdtempSync(join(tmpdir(), "homecell-node-relay-test-"));
  key = join(root, "key.pem");
  cert = join(root, "cert.pem");
  execFileSync("openssl", [
    "req", "-x509", "-newkey", "rsa:2048", "-nodes",
    "-keyout", key, "-out", cert, "-days", "1", "-subj", "/CN=127.0.0.1",
  ], { stdio: "ignore" });

  barkRequests = [];
  barkServer = createHttpServer((req, res) => {
    const chunks: Buffer[] = [];
    req.on("data", (chunk: Buffer) => chunks.push(chunk));
    req.on("end", () => {
      barkRequests.push({ path: req.url ?? "", body: Buffer.concat(chunks).toString("utf8") });
      res.writeHead(200, { "content-type": "application/json" }).end("{}");
    });
  });
  const barkListening = once(barkServer, "listening");
  barkServer.listen(0, "127.0.0.1");
  await barkListening;
  const address = barkServer.address();
  if (!address || typeof address === "string") throw new Error("Bark stub did not bind a TCP port");
  barkUrl = `http://127.0.0.1:${address.port}`;
});

beforeEach(async () => {
  dataDir = mkdtempSync(join(root, "data-"));
  sockets = [];
  events = [];
  barkRequests = [];
  server = createRelayServer({
    key: readFileSync(key),
    cert: readFileSync(cert),
    enrollToken: ENROLL,
    turnSecret: TURN_SECRET,
    publicHost: ROOM_HOST,
    dataDir,
    barkUrl,
  }, (line) => events.push(JSON.parse(line) as Json));
  port = await listen(server);
});

afterEach(async () => {
  await Promise.all(sockets.map(closeSocket));
  if (server) await new Promise<void>((resolve, reject) => server!.close((error) => error ? reject(error) : resolve()));
  server = undefined;
  rmSync(dataDir, { recursive: true, force: true });
});

afterAll(async () => {
  const barkClosed = once(barkServer, "close");
  barkServer.close();
  await barkClosed;
  rmSync(root, { recursive: true, force: true });
});

describe("self-hosted relay", () => {
  it("creates rooms once and rejects a wrong enrollment token", async () => {
    const room = nextRoom();
    const phoneHash = sha256(PHONE);
    const clientHash = sha256(CLIENT);
    const body = JSON.stringify({ room, phoneHash, clientHash });
    expect((await request("/v1/rooms", { method: "POST", token: "wrong", body })).status).toBe(401);
    const created = await request("/v1/rooms", { method: "POST", token: ENROLL, body });
    expect(created.status).toBe(201);
    expect(JSON.parse(created.body)).toEqual({ room });
    const duplicate = await request("/v1/rooms", { method: "POST", token: ENROLL, body });
    expect(duplicate.status).toBe(409);
    const persisted = JSON.parse(readFileSync(join(dataDir, "rooms.json"), "utf8")) as Record<string, Json>;
    expect(persisted[room]).toMatchObject({ phoneHash, clientHash, created: expect.any(Number) });
  });

  it("rejects a WebSocket upgrade with the wrong room secret over HTTP", async () => {
    const room = await createRoom();
    expect(await expectUpgradeStatus(room, "phone", CLIENT)).toBe(401);
  });

  it("announces peers and forwards binary frames unchanged in both directions", async () => {
    const room = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    await until(phone, () => jsonFrames(phone).some((frame) => frame.t === "peer"));
    expect(jsonFrames(phone).filter((frame) => frame.t === "peer").map((frame) => frame.up)).toEqual([false]);

    const client = await connect(room, "client", CLIENT);
    await until(phone, () => jsonFrames(phone).filter((frame) => frame.t === "peer").length === 2 &&
      jsonFrames(client).some((frame) => frame.t === "peer"));
    expect(jsonFrames(phone).filter((frame) => frame.t === "peer").map((frame) => frame.up)).toEqual([false, true]);
    expect(jsonFrames(client).filter((frame) => frame.t === "peer").map((frame) => frame.up)).toEqual([true]);

    client.ws.send(Buffer.from([1, 2, 3, 255]));
    phone.ws.send(Buffer.from([9, 8]));
    await until(phone, () => phone.binaries.length === 1);
    await until(client, () => client.binaries.length === 1);
    expect([...phone.binaries[0]]).toEqual([1, 2, 3, 255]);
    expect([...client.binaries[0]]).toEqual([9, 8]);
  });

  it("announces peer-down when a connected peer closes", async () => {
    const room = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    const client = await connect(room, "client", CLIENT);
    await until(phone, () => jsonFrames(phone).filter((frame) => frame.t === "peer").length === 2);

    const closed = once(client.ws, "close");
    client.ws.close(1000, "bye");
    await closed;
    await until(phone, () => jsonFrames(phone).filter((frame) => frame.t === "peer").length === 3);
    expect(jsonFrames(phone).filter((frame) => frame.t === "peer").map((frame) => frame.up)).toEqual([false, true, false]);
  });

  it("answers text ping with pong", async () => {
    const room = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    phone.ws.send("ping");
    await until(phone, () => phone.texts.includes("pong"));
  });

  it("stores role uploads and reads them in newest-first order with the enrollment token", async () => {
    const room = await createRoom();
    const response = await postDiag(room);
    expect(response.status).toBe(204);
    expect(events).toContainEqual({ ev: "diag", role: "phone", entries: 1 });
    expect(JSON.stringify(events)).not.toContain("relay failed");
    const read = await getDiag(room);
    expect(read.status).toBe(200);
    const { uploads } = JSON.parse(read.body) as { uploads: { role: string; app: string; entries: unknown[] }[] };
    expect(uploads.map(({ role, app }) => [role, app])).toEqual([["phone", DIAG_BODY.app]]);
    expect(uploads[0].entries).toEqual([DIAG_ENTRY]);
    const persisted = JSON.parse(readFileSync(join(dataDir, "diag", `${room}.json`), "utf8")) as { uploads: unknown[] };
    expect(persisted.uploads).toHaveLength(1);
  });

  it("rejects a wrong role secret and an unknown room", async () => {
    const room = await createRoom();
    expect((await postDiag(room, "phone", CLIENT)).status).toBe(401);
    expect((await postDiag(nextRoom())).status).toBe(404);
  });

  it("requires the enrollment token to read diagnostics", async () => {
    const room = await createRoom();
    expect((await getDiag(room, "wrong")).status).toBe(401);
  });

  it("rejects malformed entries", async () => {
    const room = await createRoom();
    const response = await postDiag(room, "phone", PHONE, { ...DIAG_BODY, entries: [{ ...DIAG_ENTRY, n: "2" }] });
    expect(response.status).toBe(400);
    expect(JSON.parse(response.body)).toEqual({ error: "bad_shape" });
  });

  it("rejects bodies larger than 32 KiB", async () => {
    const room = await createRoom();
    const response = await postDiag(room, "phone", PHONE, {
      app: "x".repeat(32 * 1024), sent: DIAG_BODY.sent, entries: [],
    });
    expect(response.status).toBe(413);
  });

  it("drops uploads older than 35 days on write", async () => {
    const start = Date.now();
    const clock = vi.spyOn(Date, "now").mockReturnValue(start);
    try {
      const room = await createRoom();
      expect((await postDiag(room, "phone", PHONE, { ...DIAG_BODY, app: "old" })).status).toBe(204);
      clock.mockReturnValue(start + 36 * 24 * 60 * 60 * 1000);
      expect((await postDiag(room, "phone", PHONE, { ...DIAG_BODY, app: "new" })).status).toBe(204);
      const read = await getDiag(room);
      const { uploads } = JSON.parse(read.body) as { uploads: { app: string }[] };
      expect(uploads.map(({ app }) => app)).toEqual(["new"]);
    } finally {
      clock.mockRestore();
    }
  });

  it("keeps at most 30 uploads per role in newest-first order", async () => {
    const room = await createRoom();
    for (let i = 0; i < 32; i++) {
      expect((await postDiag(room, "phone", PHONE, { ...DIAG_BODY, app: `phone-${i}` })).status).toBe(204);
    }
    expect((await postDiag(room, "client", CLIENT, { ...DIAG_BODY, app: "client" })).status).toBe(204);

    const read = await getDiag(room);
    const { uploads } = JSON.parse(read.body) as { uploads: { role: string; app: string; received: number }[] };
    expect(uploads).toHaveLength(31);
    expect(uploads.map(({ app }) => app)).toEqual([
      "client", ...Array.from({ length: 30 }, (_, i) => `phone-${31 - i}`),
    ]);
    expect(uploads.every((upload, i) => i === 0 || uploads[i - 1].received > upload.received)).toBe(true);
  });

  it("forwards signaling only when its text frame is within the protocol limit", async () => {
    const room = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    const client = await connect(room, "client", CLIENT);
    const frame = '{ "t" : "sig", "k" : "offer" }';
    client.ws.send(frame);
    await until(phone, () => phone.texts.includes(frame));

    const oversized = JSON.stringify({ t: "sig", sdp: "x".repeat(16_384) });
    expect(oversized.length).toBeGreaterThan(16_384);
    client.ws.send(oversized);
    client.ws.send(Buffer.from([0]));
    await until(phone, () => phone.binaries.length === 1);
    expect(phone.texts).not.toContain(oversized);
  });

  it("replaces a role without sending peer-down", async () => {
    const room = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    const oldClient = await connect(room, "client", CLIENT);
    await until(phone, () => jsonFrames(phone).filter((frame) => frame.t === "peer").length === 2);
    const oldClosed = once(oldClient.ws, "close");
    const newClient = await connect(room, "client", CLIENT);
    await oldClosed;
    await until(phone, () => jsonFrames(phone).filter((frame) => frame.t === "peer").length === 3);

    expect(oldClient.close).toEqual({ code: 4000, reason: "replaced" });
    expect(jsonFrames(phone).filter((frame) => frame.t === "peer").map((frame) => frame.up)).toEqual([false, true, true]);
    newClient.ws.send(Buffer.from([7]));
    await until(phone, () => phone.binaries.length === 1);
    expect([...phone.binaries[0]]).toEqual([7]);
    expect(jsonFrames(phone).filter((frame) => frame.t === "peer").map((frame) => frame.up)).toEqual([false, true, true]);
  });

  it("returns coturn REST credentials derived from the room role", async () => {
    const room = await createRoom();
    const before = Math.floor(Date.now() / 1000);
    const response = await request(`/v1/rooms/${room}/turn?role=phone`, { method: "POST", token: PHONE });
    const after = Math.floor(Date.now() / 1000);
    expect(response.status).toBe(200);
    const payload = JSON.parse(response.body) as { iceServers: { urls: string[]; username: string; credential: string }[] };
    expect(payload.iceServers).toHaveLength(1);
    const [ice] = payload.iceServers;
    expect(ice.urls).toEqual([
      `stun:${ROOM_HOST}:3478`,
      `turn:${ROOM_HOST}:3478?transport=udp`,
      `turn:${ROOM_HOST}:3478?transport=tcp`,
    ]);
    expect(ice.username).toMatch(/^\d+:.*-phone$/);
    const [expiry, identity] = ice.username.split(":");
    expect(Number(expiry)).toBeGreaterThanOrEqual(before + 7200);
    expect(Number(expiry)).toBeLessThanOrEqual(after + 7200);
    expect(identity).toBe(`${room}-phone`);
    expect(ice.credential).toBe(createHmac("sha1", TURN_SECRET).update(ice.username).digest("base64"));
  });

  it("suppresses foreground Bark pushes and posts notification deletes with their id", async () => {
    const room = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    const client = await connect(room, "client", CLIENT);
    client.ws.send(JSON.stringify({ t: "fg" }));
    client.ws.send(Buffer.from([0]));
    await until(phone, () => phone.binaries.length === 1);

    phone.ws.send(JSON.stringify({
      t: "push", id: "suppressed", device: "test-device", ct: "ciphertext", iv: "abcdefgh12345678", nid: "call-7",
    }));
    await until(phone, () => jsonFrames(phone).some((frame) => frame.t === "pushed" && frame.id === "suppressed"));
    expect(jsonFrames(phone).find((frame) => frame.t === "pushed" && frame.id === "suppressed")).toMatchObject({
      sent: false, status: 0, reason: "foreground",
    });
    expect(barkRequests).toHaveLength(0);

    phone.ws.send(JSON.stringify({
      t: "push", id: "clear-1", device: "test-device", nid: "call-7", delete: true, force: true,
    }));
    await until(phone, () => jsonFrames(phone).some((frame) => frame.t === "pushed" && frame.id === "clear-1"));
    expect(barkRequests).toHaveLength(1);
    expect(jsonFrames(phone).find((frame) => frame.t === "pushed" && frame.id === "clear-1")).toMatchObject({
      sent: true, status: 200,
    });
    expect(barkRequests).toEqual([{ path: "/test-device", body: "id=call-7&delete=1" }]);
    const logText = JSON.stringify(events);
    expect(logText).not.toContain("ciphertext");
    expect(logText).not.toContain(PHONE);
    expect(logText).not.toContain(CLIENT);
    expect(logText).not.toContain(ENROLL);
    expect(logText).not.toContain(TURN_SECRET);
  });
});

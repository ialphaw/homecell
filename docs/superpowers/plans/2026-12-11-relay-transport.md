# Relay Transport Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Carry Tether's end-to-end encrypted link between the A52 (SIM, at home) and the iPhone 18 Pro over the internet through a Cloudflare relay, with Bark pushes to wake the iPhone.

**Architecture:** A Cloudflare Worker + Durable Object pairs one phone socket with one client socket per room and forwards Tether's byte stream untouched. The Android app gets a `RelayTransport` (OkHttp WebSocket) that feeds the existing `Hub`; the iPhone's `TetherLink` gets a relay pipe that reuses its handshake/session code. Pushes go A52 → relay → Bark, AES-encrypted for the Bark app.

**Tech Stack:** TypeScript + Wrangler 4 + `@cloudflare/vitest-plugin` (relay); Kotlin, OkHttp 4.12, JUnit 4, MockWebServer (Android); Swift, URLSessionWebSocketTask, XCTest (iOS).

**Spec:** `docs/superpowers/specs/2026-12-11-relay-transport-design.md`

## Global Constraints

- Repository root: `/Users/amirabbasvaziri/Development/projects/iphone_fuckup` (fork of amirwmr/tether 1.3.8), branch `relay`. Always use absolute paths.
- Never change the Tether wire protocol (handshake, records, message types) other than adding extension `x.online.ialphaw.relay`.
- Relay host `bridge.ialphaw.online`; Worker name `tether-relay`; Durable Object class `Room`, binding `ROOMS`, SQLite-backed (`new_sqlite_classes`).
- Room id: 22-char base64url (16 random bytes). Secrets: 43-char base64url (32 random bytes). Hashes: lowercase hex SHA-256 of the secret's UTF-8 text.
- Bark encryption: AES-256-CBC, PKCS7, key = 32 ASCII alphanumeric chars, IV = 16 ASCII alphanumeric chars (random per push), ciphertext = standard Base64 with padding.
- Foreground suppression window 15 000 ms at the relay; iPhone sends `{"t":"fg"}` every 10 s while active.
- Reconnect backoff: Android 1, 2, 4 … capped at 60 s; iPhone 1, 2, 4 … capped at 30 s.
- Never log the enrollment token, room secrets, Bark device key or Bark key.
- Android: project-local toolchain in `.tools/` (git-ignored): run Gradle as `source /Users/amirabbasvaziri/Development/projects/iphone_fuckup/.tools/env.sh && ./gradlew --console=plain …` from `android/`. Never install anything globally (no brew, no global npm/pip, nothing under ~/ outside the project); Docker images are fine.
- Android strings: add every new user-visible string to `values/strings.xml` and `values-fa/strings.xml` (Persian).
- New Kotlin files live in package `app.tether.relay` (`android/app/src/main/java/app/tether/relay/`), tests in `android/app/src/test/java/app/tether/relay/`.
- Implementers never dispatch subagents.

## File Structure

| File | Responsibility |
|---|---|
| `relay/` (new) | Worker, Durable Object, tests, Wrangler config |
| `android/app/src/main/java/app/tether/relay/RelayConfig.kt` | Room config value type, generation, URL/QR derivation |
| `android/app/src/main/java/app/tether/relay/RelayStore.kt` | Persists config + Bark settings in prefs file `relay` |
| `android/app/src/main/java/app/tether/relay/BarkCrypto.kt` | AES-256-CBC sealing for Bark |
| `android/app/src/main/java/app/tether/relay/RelayPush.kt` | Bark payload JSON for ring / clear / SMS, one-time-code detection, push frame |
| `android/app/src/main/java/app/tether/relay/RelayClient.kt` | Room WebSocket, backoff, peer events, push send/result |
| `android/app/src/main/java/app/tether/relay/RelayTransport.kt` | `Transport` over the room socket |
| `android/app/src/main/java/app/tether/relay/RelayExtension.kt` | `x.online.ialphaw.relay` (Bark config, test push) |
| `android/app/src/main/java/app/tether/ui/RelayActivity.kt` | Settings › Relay screen |
| `ios/TetherCore/Sources/TetherCore/Util.swift` | `PairingCode.relay` parsing |
| `ios/TetherCore/Sources/TetherCore/RelayConfig.swift` | iOS relay config value type |
| `ios/TetherCore/Sources/TetherCore/TetherLink.swift` | Relay pipe inside the link |
| `ios/Tether/...` | Relay settings UI, fg heartbeat, extension client |

---

### Task 1: Relay Worker

**Files:**
- Create: `relay/package.json`, `relay/wrangler.jsonc`, `relay/vitest.config.ts`, `relay/tsconfig.json`, `relay/.gitignore`, `relay/src/index.ts`, `relay/test/relay.test.ts`

**Interfaces:**
- Produces: HTTP/WebSocket API exactly as in the spec §1 (routes, `peer`, `fg`, `push`, `pushed`, `ping`→`pong`, close code 4000 `replaced`). Exported `sha256hex(s: string): Promise<string>`, `FOREGROUND_MS = 15_000`, class `Room`.

- [ ] **Step 1: Create the project files** with exactly this content.

`relay/package.json`:
```json
{
  "name": "tether-relay",
  "private": true,
  "type": "module",
  "scripts": {
    "test": "vitest run",
    "typecheck": "tsc --noEmit",
    "deploy": "wrangler deploy"
  },
  "devDependencies": {
    "@cloudflare/vitest-plugin": "1.11.3",
    "@cloudflare/workers-types": "5.20261209.1",
    "typescript": "5.9.3",
    "vitest": "4.1.12",
    "wrangler": "4.173.1"
  },
  "allowScripts": {
    "esbuild@0.28.2": true,
    "workerd@1.20261208.1": true
  }
}
```

`relay/wrangler.jsonc`:
```jsonc
{
  "$schema": "node_modules/wrangler/config-schema.json",
  "name": "tether-relay",
  "main": "src/index.ts",
  "compatibility_date": "2026-12-01",
  "routes": [{ "pattern": "bridge.ialphaw.online", "custom_domain": true }],
  "workers_dev": false,
  "durable_objects": { "bindings": [{ "name": "ROOMS", "class_name": "Room" }] },
  "migrations": [{ "tag": "v1", "new_sqlite_classes": ["Room"] }],
  "observability": { "enabled": true }
}
```

`relay/vitest.config.ts`:
```ts
import { cloudflareTest } from "@cloudflare/vitest-plugin";
import { defineConfig } from "vitest/config";

export default defineConfig({
  plugins: [
    cloudflareTest({
      wrangler: { configPath: "./wrangler.jsonc" },
      miniflare: { bindings: { ENROLL_TOKEN: "test-enroll-token", BARK_URL: "https://bark.test" } },
    }),
  ],
});
```

`relay/tsconfig.json`:
```json
{
  "compilerOptions": {
    "target": "es2022",
    "module": "es2022",
    "moduleResolution": "bundler",
    "lib": ["es2022"],
    "types": ["@cloudflare/workers-types", "@cloudflare/vitest-plugin/types"],
    "strict": true,
    "noEmit": true,
    "skipLibCheck": true
  },
  "include": ["src/**/*.ts", "test/**/*.ts"]
}
```

`relay/.gitignore`:
```
node_modules/
.wrangler/
```

- [ ] **Step 2: Install.** `cd relay && npm install --no-audit --no-fund && npm approve-scripts workerd esbuild && npm rebuild workerd esbuild` (npm on this Mac blocks install scripts until approved).

- [ ] **Step 3: Write the tests** — `relay/test/relay.test.ts`:
```ts
import { exports } from "cloudflare:workers";
import { afterEach, describe, expect, it, vi } from "vitest";
import { sha256hex } from "../src/index";

// The main Worker's fetch handler (`exports` is untyped without `wrangler types`).
const relay = (exports as unknown as { default: Fetcher }).default;
const ENROLL = "test-enroll-token";
const PHONE = "p".repeat(43);
const CLIENT = "c".repeat(43);
let roomSeq = 0;

function newRoomId(): string {
  roomSeq += 1;
  return `room${String(roomSeq).padStart(18, "0")}`; // 22 chars
}

async function createRoom(room = newRoomId(), token = ENROLL): Promise<{ room: string; res: Response }> {
  const res = await relay.fetch("https://relay.test/v1/rooms", {
    method: "POST",
    headers: { Authorization: `Bearer ${token}`, "content-type": "application/json" },
    body: JSON.stringify({ room, phoneHash: await sha256hex(PHONE), clientHash: await sha256hex(CLIENT) }),
  });
  return { room, res };
}

interface Sock { ws: WebSocket; texts: Record<string, unknown>[]; bins: Uint8Array[]; closed: { code: number } | null }

async function connect(room: string, role: string, secret: string): Promise<Sock> {
  const res = await relay.fetch(`https://relay.test/v1/rooms/${room}/ws?role=${role}`, {
    headers: { Upgrade: "websocket", Authorization: `Bearer ${secret}` },
  });
  expect(res.status).toBe(101);
  const ws = res.webSocket!;
  const s: Sock = { ws, texts: [], bins: [], closed: null };
  ws.addEventListener("message", (e: MessageEvent) => {
    if (typeof e.data === "string") s.texts.push(e.data === "pong" ? { t: "pong" } : JSON.parse(e.data));
    else s.bins.push(new Uint8Array(e.data as ArrayBuffer));
  });
  ws.addEventListener("close", (e: CloseEvent) => { s.closed = { code: e.code }; });
  ws.binaryType = "arraybuffer";
  ws.accept();
  return s;
}

async function until(cond: () => boolean, ms = 2000): Promise<void> {
  const end = Date.now() + ms;
  while (!cond()) {
    if (Date.now() > end) throw new Error("timed out");
    await new Promise((r) => setTimeout(r, 10));
  }
}

const peerEvents = (s: Sock) => s.texts.filter((m) => m.t === "peer").map((m) => m.up);

afterEach(() => vi.restoreAllMocks());

describe("room creation", () => {
  it("creates a room once with the enrollment token", async () => {
    const { room, res } = await createRoom();
    expect(res.status).toBe(201);
    expect((await createRoom(room)).res.status).toBe(409);
  });

  it("rejects a wrong enrollment token", async () => {
    expect((await createRoom(newRoomId(), "nope")).res.status).toBe(401);
  });

  it("rejects a malformed room id", async () => {
    expect((await createRoom("short")).res.status).toBe(400);
  });
});

describe("sockets", () => {
  it("refuses a wrong secret and an unknown room", async () => {
    const { room } = await createRoom();
    const bad = await relay.fetch(`https://relay.test/v1/rooms/${room}/ws?role=phone`, {
      headers: { Upgrade: "websocket", Authorization: `Bearer ${CLIENT}` },
    });
    expect(bad.status).toBe(401);
    const unknown = await relay.fetch(`https://relay.test/v1/rooms/${newRoomId()}/ws?role=phone`, {
      headers: { Upgrade: "websocket", Authorization: `Bearer ${PHONE}` },
    });
    expect(unknown.status).toBe(404);
  });

  it("requires an upgrade", async () => {
    const { room } = await createRoom();
    const res = await relay.fetch(`https://relay.test/v1/rooms/${room}/ws?role=phone`, {
      headers: { Authorization: `Bearer ${PHONE}` },
    });
    expect(res.status).toBe(426);
  });

  it("announces peers and forwards bytes both ways unchanged", async () => {
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    await until(() => phone.texts.length > 0);
    expect(peerEvents(phone)).toEqual([false]);
    const client = await connect(room, "client", CLIENT);
    await until(() => peerEvents(phone).length === 2 && peerEvents(client).length === 1);
    expect(peerEvents(phone)).toEqual([false, true]);
    expect(peerEvents(client)).toEqual([true]);

    client.ws.send(new Uint8Array([1, 2, 3, 255]));
    phone.ws.send(new Uint8Array([9, 8]));
    await until(() => phone.bins.length === 1 && client.bins.length === 1);
    expect([...phone.bins[0]]).toEqual([1, 2, 3, 255]);
    expect([...client.bins[0]]).toEqual([9, 8]);
  });

  it("replaces an older socket of the same role without a peer-down", async () => {
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    const c1 = await connect(room, "client", CLIENT);
    await until(() => peerEvents(phone).length === 2);
    const c2 = await connect(room, "client", CLIENT);
    await until(() => c1.closed !== null);
    expect(c1.closed!.code).toBe(4000);
    await until(() => peerEvents(phone).length === 3);
    expect(peerEvents(phone)).toEqual([false, true, true]);
    c2.ws.send(new Uint8Array([7]));
    await until(() => phone.bins.length === 1);
    expect([...phone.bins[0]]).toEqual([7]);
    // The old socket's close reached the relay before this frame: it must not have announced a peer-down.
    expect(peerEvents(phone)).toEqual([false, true, true]);
  });

  it("tells the phone when the client leaves", async () => {
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    const client = await connect(room, "client", CLIENT);
    await until(() => peerEvents(phone).length === 2);
    client.ws.close(1000, "bye");
    await until(() => peerEvents(phone).length === 3);
    expect(peerEvents(phone)).toEqual([false, true, false]);
  });

  it("answers the ping keep-alive", async () => {
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    phone.ws.send("ping");
    await until(() => phone.texts.some((m) => m.t === "pong"));
  });
});

describe("push", () => {
  const push = { t: "push", device: "AbCd_1234", ct: "Y2lwaGVy", iv: "abcdefgh12345678" };

  async function pushed(phone: Sock, n: number): Promise<Record<string, unknown>> {
    await until(() => phone.texts.filter((m) => m.t === "pushed").length === n);
    return phone.texts.filter((m) => m.t === "pushed")[n - 1];
  }

  it("posts the ciphertext to Bark when the client is not in the foreground", async () => {
    const spy = vi.spyOn(globalThis, "fetch").mockResolvedValue(new Response("{}", { status: 200 }));
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    phone.ws.send(JSON.stringify(push));
    expect(await pushed(phone, 1)).toEqual({ t: "pushed", sent: true, status: 200 });
    expect(spy).toHaveBeenCalledTimes(1);
    const [url, init] = spy.mock.calls[0] as [string, RequestInit];
    expect(url).toBe("https://bark.test/AbCd_1234");
    expect(new URLSearchParams(init.body as string).get("ciphertext")).toBe("Y2lwaGVy");
    expect(new URLSearchParams(init.body as string).get("iv")).toBe("abcdefgh12345678");
  });

  it("skips the push while the client is in the foreground, unless forced", async () => {
    const spy = vi.spyOn(globalThis, "fetch").mockResolvedValue(new Response("{}", { status: 200 }));
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    const client = await connect(room, "client", CLIENT);
    client.ws.send(JSON.stringify({ t: "fg" }));
    // A socket's messages are handled in order: once this marker reaches the phone, the fg was recorded.
    client.ws.send(new Uint8Array([0]));
    await until(() => phone.bins.length === 1);
    phone.ws.send(JSON.stringify(push));
    expect(await pushed(phone, 1)).toEqual({ t: "pushed", sent: false, status: 0 });
    phone.ws.send(JSON.stringify({ ...push, force: true }));
    expect(await pushed(phone, 2)).toEqual({ t: "pushed", sent: true, status: 200 });
    expect(spy).toHaveBeenCalledTimes(1);
  });

  it("rejects a malformed push without calling Bark", async () => {
    const spy = vi.spyOn(globalThis, "fetch");
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    phone.ws.send(JSON.stringify({ ...push, iv: "short" }));
    expect(await pushed(phone, 1)).toEqual({ t: "pushed", sent: false, status: 400 });
    expect(spy).not.toHaveBeenCalled();
  });

  it("ignores push requests from the client role", async () => {
    const spy = vi.spyOn(globalThis, "fetch");
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    const client = await connect(room, "client", CLIENT);
    client.ws.send(JSON.stringify(push));
    client.ws.send(new Uint8Array([0])); // handled after the push request
    await until(() => phone.bins.length === 1);
    expect(client.texts.filter((m) => m.t === "pushed")).toEqual([]);
    expect(spy).not.toHaveBeenCalled();
  });
});
```

- [ ] **Step 4: Run them, expect failure** — `npx vitest run` → fails (no `src/index.ts`).

- [ ] **Step 5: Write the Worker** — `relay/src/index.ts`:
```ts
// Tether relay: pairs one Android phone (role "phone") with one client (role "client") per room and forwards
// Tether's end-to-end encrypted byte stream between them. It never sees plaintext.
// Design: docs/superpowers/specs/2026-12-11-relay-transport-design.md
import { DurableObject } from "cloudflare:workers";

export interface Env {
  ROOMS: DurableObjectNamespace<Room>;
  ENROLL_TOKEN: string;
  BARK_URL?: string;
}

type Role = "phone" | "client";
interface RoomRecord { phoneHash: string; clientHash: string; created: number }
interface Attachment { role: Role; fg: number }

const ROOM_RE = /^[A-Za-z0-9_-]{22}$/;
const HASH_RE = /^[0-9a-f]{64}$/;
const DEVICE_RE = /^[A-Za-z0-9_-]{1,64}$/;
const IV_RE = /^[A-Za-z0-9]{16}$/;
const WS_PATH = /^\/v1\/rooms\/([A-Za-z0-9_-]{22})\/ws$/;
/** A client that said it is in the foreground within this window gets no push (it rings in the app). */
export const FOREGROUND_MS = 15_000;
const MAX_CT = 8192;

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
    const m = url.pathname.match(WS_PATH);
    if (m) {
      if (req.method !== "GET" || req.headers.get("Upgrade")?.toLowerCase() !== "websocket") return json(426, { error: "upgrade_required" });
      const role = url.searchParams.get("role");
      if (role !== "phone" && role !== "client") return json(400, { error: "bad_role" });
      if (!bearer(req)) return json(401, { error: "unauthorized" });
      return env.ROOMS.get(env.ROOMS.idFromName(m[1])).fetch(req);
    }
    return json(404, { error: "not_found" });
  },
} satisfies ExportedHandler<Env>;

export class Room extends DurableObject<Env> {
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
    const rec = await this.ctx.storage.get<RoomRecord>("room");
    if (!rec) return json(404, { error: "no_room" });
    const role = new URL(req.url).searchParams.get("role") as Role;
    const hash = await sha256hex(bearer(req) ?? "");
    if (!sameText(hash, role === "phone" ? rec.phoneHash : rec.clientHash)) return json(401, { error: "unauthorized" });

    for (const old of this.open(role)) old.close(4000, "replaced");
    const pair = new WebSocketPair();
    const ws = pair[1];
    this.ctx.acceptWebSocket(ws, [role]);
    ws.serializeAttachment({ role, fg: 0 } satisfies Attachment);
    const peer = this.open(other(role))[0];
    send(ws, { t: "peer", up: !!peer });
    if (peer) send(peer, { t: "peer", up: true });
    return new Response(null, { status: 101, webSocket: pair[0] });
  }

  /** Sockets of a role that are still open and not being replaced. */
  private open(role: Role, except?: WebSocket): WebSocket[] {
    return this.ctx.getWebSockets(role).filter((s) => s !== except && s.readyState === WebSocket.READY_STATE_OPEN);
  }

  async webSocketMessage(ws: WebSocket, msg: string | ArrayBuffer): Promise<void> {
    const att = ws.deserializeAttachment() as Attachment;
    if (typeof msg !== "string") {
      this.open(other(att.role))[0]?.send(msg);
      return;
    }
    let m: Record<string, unknown>;
    try { m = JSON.parse(msg); } catch { return; }
    if (att.role === "client" && m.t === "fg") {
      ws.serializeAttachment({ ...att, fg: Date.now() } satisfies Attachment);
    } else if (att.role === "phone" && m.t === "push") {
      send(ws, { t: "pushed", ...(await this.push(m)) });
    }
  }

  private async push(m: Record<string, unknown>): Promise<{ sent: boolean; status: number }> {
    const { device, ct, iv, force } = m;
    if (typeof device !== "string" || !DEVICE_RE.test(device) || typeof ct !== "string" || ct.length === 0 ||
        ct.length > MAX_CT || typeof iv !== "string" || !IV_RE.test(iv)) return { sent: false, status: 400 };
    const client = this.open("client")[0];
    const fg = client ? (client.deserializeAttachment() as Attachment).fg : 0;
    if (force !== true && Date.now() - fg < FOREGROUND_MS) return { sent: false, status: 0 };
    const base = (this.env.BARK_URL || "https://api.day.app").replace(/\/+$/, "");
    try {
      const r = await fetch(`${base}/${device}`, {
        method: "POST",
        headers: { "content-type": "application/x-www-form-urlencoded" },
        body: new URLSearchParams({ ciphertext: ct, iv }).toString(),
      });
      return { sent: r.ok, status: r.status };
    } catch {
      return { sent: false, status: 0 };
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
```

- [ ] **Step 6: Verify** — `npx tsc --noEmit` (no output) and `npx vitest run` → `Tests  13 passed (13)`.

- [ ] **Step 7: Commit** `relay/` (including `package-lock.json`, excluding `node_modules`) with message `feat(relay): Cloudflare relay worker for Tether over the internet`.

---

### Task 2: Android relay core (config, store, Bark crypto, push payloads)

**Files:**
- Create: `android/app/src/main/java/app/tether/relay/RelayConfig.kt`, `RelayStore.kt`, `BarkCrypto.kt`, `RelayPush.kt`
- Test: `android/app/src/test/java/app/tether/relay/RelayConfigTest.kt`, `BarkCryptoTest.kt`, `RelayPushTest.kt`

**Interfaces (Produces — exact):**
```kotlin
package app.tether.relay

data class RelayConfig(val baseUrl: String, val room: String, val phoneSecret: String, val clientSecret: String) {
    /** "wss://<host[:port]>/v1/rooms/<room>/ws?role=phone"; "ws://" when baseUrl starts with "http://". */
    fun wsUrl(): String
    /** "<baseUrl>/v1/rooms" (baseUrl without trailing slash). */
    fun roomsUrl(): String
    /** base64url without padding of UTF-8 "<baseUrl>|<room>|<clientSecret>". */
    fun pairParam(): String
    companion object {
        const val DEFAULT_URL = "https://bridge.ialphaw.online"
        /** room = base64url(16 random bytes) (22 chars), secrets = base64url(32 random bytes) (43 chars), no padding. */
        fun generate(baseUrl: String, random: java.security.SecureRandom = java.security.SecureRandom()): RelayConfig
        /** Lowercase hex SHA-256 of the UTF-8 text. */
        fun sha256Hex(s: String): String
    }
}

class RelayStore(context: android.content.Context) {          // prefs file "relay", MODE_PRIVATE
    var config: RelayConfig?                                    // keys base_url, room, phone_secret, client_secret; null when any missing
    var barkDevice: String?                                     // key bark_device
    var barkKey: String?                                        // key bark_key
    var lastPush: String?                                       // key last_push, human-readable "HH:mm sent 200" etc.
    fun clear()                                                 // removes everything
}

object BarkCrypto {
    data class Sealed(val ct: String, val iv: String)
    /** AES/CBC/PKCS5Padding; key must be exactly 32 ASCII chars, iv exactly 16 ASCII chars (IllegalArgumentException otherwise). */
    fun seal(json: String, key: String, iv: String = randomIv()): Sealed
    fun randomIv(random: java.security.SecureRandom = java.security.SecureRandom()): String   // 16 chars [A-Za-z0-9]
    fun newKey(random: java.security.SecureRandom = java.security.SecureRandom()): String     // 32 chars [A-Za-z0-9]
}

object RelayPush {
    /** {title, body, call:"1", level:"timeSensitive", sound:"minuet", url:"tether://open", group:"calls", id:"call-<cid>", isArchive:"0"};
     *  body = "Incoming call" or "Incoming call · <simLabel>" when simLabel != null. */
    fun ring(cid: String, who: String, simLabel: String?): String
    /** {id:"call-<cid>", delete:"1"} */
    fun clear(cid: String): String
    /** {title: who, body: first 120 chars of text, group:"sms", url:"tether://open", level:"timeSensitive"} + copy:<code> when oneTimeCode(text) != null. */
    fun sms(who: String, text: String): String
    /** First run of 4–8 digits (ASCII, Persian ۰-۹, Arabic-Indic ٠-٩) with no digit directly before or after; returned as ASCII digits; null if none. */
    fun oneTimeCode(text: String): String?
    /** {"t":"push","device":device,"ct":sealed.ct,"iv":sealed.iv} plus "force":true only when force. */
    fun frame(device: String, sealed: BarkCrypto.Sealed, force: Boolean): String
}
```
Use `org.json.JSONObject` (already used across the app; tests have `org.json:json` on the classpath). Base64: `java.util.Base64` (URL encoder without padding for ids/secrets/pairParam; basic encoder with padding for `ct`).

- [ ] **Step 1: Write the failing tests** with at least these cases (exact values):
  - `RelayConfigTest`
    - `generate("https://bridge.ialphaw.online")`: `room.length == 22`, `phoneSecret.length == 43`, `clientSecret.length == 43`, all match `^[A-Za-z0-9_-]+$`, phone ≠ client.
    - `RelayConfig("https://bridge.ialphaw.online/", "r".repeat(22), "p".repeat(43), "c".repeat(43)).wsUrl() == "wss://bridge.ialphaw.online/v1/rooms/rrrrrrrrrrrrrrrrrrrrrr/ws?role=phone"` and `roomsUrl() == "https://bridge.ialphaw.online/v1/rooms"`.
    - `RelayConfig("http://127.0.0.1:8787", …).wsUrl()` starts with `"ws://127.0.0.1:8787/v1/rooms/"`.
    - `pairParam()` decodes (URL decoder) to `"https://bridge.ialphaw.online|rrrrrrrrrrrrrrrrrrrrrr|ccc…c"` (baseUrl normalised without trailing slash) and contains no `=`.
    - `sha256Hex("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"`.
  - `BarkCryptoTest`
    - `seal("{\"body\":\"test\",\"group\":\"sms\"}", "12345678901234567890123456789012", "abcdefghijklmnop").ct == "w3dbtUgshQLqMnw8rPzdxLODnRSTtJWqYAiDdMBp1wA="` (computed with `openssl enc -aes-256-cbc`).
    - `randomIv()` matches `^[A-Za-z0-9]{16}$`; `newKey()` matches `^[A-Za-z0-9]{32}$`; two calls differ.
    - A 31-char key throws `IllegalArgumentException`.
  - `RelayPushTest`
    - `ring("7", "Sara", null)` parses to the exact 9 keys above with body `"Incoming call"`; `ring("7","Sara","SIM 2")` body `"Incoming call · SIM 2"`.
    - `clear("7")` == JSON with exactly `id="call-7"`, `delete="1"`.
    - `sms("Bank", "Your code is 482913. Do not share")` has `copy == "482913"`, `group == "sms"`; `sms("Ali", "x".repeat(200))` body length 120 and no `copy`.
    - `oneTimeCode("کد شما ۴۸۲۹۱۳ است") == "482913"`; `oneTimeCode("call 09121234567") == null` (11 digits); `oneTimeCode("pin 123") == null`; `oneTimeCode("٠١٢٣") == "0123"`.
    - `frame("dev", Sealed("Y3Q=", "abcdefghijklmnop"), false)` has no `force` key; with `true` has `force == true`.
- [ ] **Step 2:** Run `:app:testDebugUnitTest --tests 'app.tether.relay.*'` → compilation failure.
- [ ] **Step 3:** Implement the four files to the interfaces above (`RelayStore` is untested on the JVM — it is a thin SharedPreferences wrapper).
- [ ] **Step 4:** Re-run → all pass. Then run the whole `:app:testDebugUnitTest` once → no new failures.
- [ ] **Step 5:** Commit `feat(android): relay config, Bark encryption and push payloads`.

---

### Task 3: Android relay client, transport, Hub and service wiring

**Files:**
- Create: `android/app/src/main/java/app/tether/relay/RelayClient.kt`, `RelayTransport.kt`, test `android/app/src/test/java/app/tether/relay/RelayClientTest.kt`
- Modify: `android/app/build.gradle.kts` (deps), `android/app/src/main/java/app/tether/TetherApp.kt`, `android/app/src/main/java/app/tether/link/LinkService.kt`, `android/app/src/main/java/app/tether/link/Hub.kt`

**Interfaces:**
- Consumes (Task 2): `RelayConfig`, `RelayStore`, `BarkCrypto`, `RelayPush`.
- Consumes (existing): `app.tether.link.Transport` (`label`, `address`, `packets`, `start(onBytes,onClosed)`, `write`, `close`), `Hub.onTransport(t: Transport)`, `Hub.wake(c: Connection): String`, `Hub.onCall(info)` (private), the SMS observer in `Hub` init (`app.sms.observe { … }`), `CallRegistry.isTestCall(app, cid)`, `TestGuards.isTestNumber(addr)`, `app.lists.isMuted(thread)`.
- Produces:
```kotlin
class RelayTransport internal constructor(room: String, private val sendBytes: (ByteArray) -> Boolean,
                                         private val onLocalClose: () -> Unit) : Transport {
    override val label = "relay"; override val address = "relay:$room"; override val packets = false
    fun deliver(bytes: ByteArray)     // from the socket: onBytes(bytes, bytes.size) once started
    fun peerGone()                     // the peer left: onClosed() once, no onLocalClose
    // write(): IOException when closed or when sendBytes returns false. close(): marks closed, onClosed() once, then onLocalClose().
}

class RelayClient(private val store: RelayStore, private val http: okhttp3.OkHttpClient,
                  private val onTransport: (Transport) -> Unit,
                  private val schedule: (delayMs: Long, block: () -> Unit) -> Unit) {
    @Volatile var connected: Boolean; @Volatile var peerUp: Boolean
    fun start()                                    // no-op without config; opens the socket
    fun stop()                                     // closes socket (1000), cancels reconnect, closes the transport
    /** Seals [json] with the stored Bark key and sends a push frame. Returns false (and does nothing) without Bark config or socket. */
    fun push(json: String, force: Boolean = false, onResult: ((sent: Boolean, status: Int) -> Unit)? = null): Boolean
    fun addListener(l: () -> Unit)                 // state changes (connected, peerUp, lastPush)
    companion object { fun backoffMs(attempt: Int): Long }   // 1000 * 2^attempt, capped at 60_000 (attempt 0 → 1000)
}
```
`TetherApp` gets `lateinit var relay: RelayClient` built in `onCreate` with `RelayStore(this)`, an `OkHttpClient` with `pingInterval(30, SECONDS)`, `onTransport = { hub.onTransport(it) }`, and `schedule` backed by a `Handler(Looper.getMainLooper())`.

Behaviour (spec §2):
- Socket: `Request` to `config.wsUrl()` with header `Authorization: Bearer <phoneSecret>`.
- Text `{"t":"peer","up":true}` → close any current transport (`peerGone()`), create a new `RelayTransport`, call `onTransport`. `{"up":false}` → current `peerGone()`, `peerUp=false`.
- Binary → current transport `deliver`; dropped when none.
- `{"t":"pushed","sent":b,"status":n}` → `store.lastPush = "<HH:mm> sent <n>"` or `"<HH:mm> skipped (iPhone open)"` when `!sent && status == 0` or `"<HH:mm> failed <n>"`; resolves the oldest pending `onResult` (FIFO); notifies listeners.
- `onClosed`/`onFailure` → `connected=false`, `peerUp=false`, current transport `peerGone()`, schedule reconnect with `backoffMs(attempt++)`; attempt resets on open. `stop()` prevents reconnects.
- Transport closed locally (Hub ended the session) → close the socket with 1000 and reconnect after 0 ms (spec: one socket carries at most one session).
- `Hub.wake(c)`: return `"relay: no wake"` when `c.transport is RelayTransport` (before touching the peripheral).
- Pushes in `Hub` (only `if (app.relay.push(...))` — the client itself refuses without config):
  - `onCall`: `info.dir == "in" && info.state == "ringing"` and the cid was not pushed yet and `!CallRegistry.isTestCall(app, info.cid)` → `RelayPush.ring(cid, info.name ?: info.num, simLabel)` where `simLabel` is the SIM's display name when the phone has two active SIMs, else null (use the existing SIM repo; if none is reachable from `Hub`, pass null). Remember the cid.
  - Any later state of a remembered cid other than `"ringing"` → `push(RelayPush.clear(cid), force = true)` once, forget the cid.
  - SMS observer: `s.box == 1 && forwardable(s) && !app.lists.isMuted(s.thread) && !TestGuards.isTestNumber(s.addr)` → `RelayPush.sms(name ?: s.addr, s.body)` where `name` comes from the existing contacts lookup the Hub/app already uses for numbers (if none exists, use `s.addr`).
- `LinkService.onCreate` → `app.relay.start()`; `onDestroy` → `app.relay.stop()`.
- Dependencies: `implementation("com.squareup.okhttp3:okhttp:4.12.0")`, `testImplementation("com.squareup.okhttp3:mockwebserver:4.12.0")`.

- [ ] **Step 1: Write the failing tests** in `RelayClientTest` using `MockWebServer` (`server.enqueue(MockResponse().withWebSocketUpgrade(listener))`) and a synchronous `schedule` that records delays:
  - `backoffMs(0)==1000`, `(1)==2000`, `(5)==32000`, `(6)==60000`, `(20)==60000`.
  - start() sends the `Authorization: Bearer <phoneSecret>` header to path `/v1/rooms/<room>/ws?role=phone`.
  - server sends `{"t":"peer","up":true}` → `onTransport` called once with a `RelayTransport` whose `label=="relay"`; server binary `[1,2,3]` → the transport's `onBytes` receives exactly `[1,2,3]`; `transport.write(byteArrayOf(9))` → server receives binary `[9]`.
  - `{"t":"peer","up":false}` → the transport's `onClosed` fires exactly once and later `write` throws `IOException`.
  - `push(json)` with `store` Bark config (device `"dev"`, key 32 chars) → server receives a text frame whose JSON has `t=="push"`, `device=="dev"`, a 16-char `iv`, and `ct` that `BarkCrypto.seal(json, key, iv).ct` reproduces; without Bark config `push` returns false and nothing is sent.
  - server sends `{"t":"pushed","sent":true,"status":200}` → the `onResult` callback gets `(true, 200)`.
  - server closes the socket → `schedule` was called with 1000, and the reconnect opens a second socket (server sees a second upgrade request).
  - Use a fake `RelayStore`: make `RelayStore` an `open class` with a no-arg test seam, or extract `interface RelayPrefs` — the implementer chooses, the test must not need Android.
- [ ] **Step 2:** Run → fails. **Step 3:** Implement. **Step 4:** `:app:testDebugUnitTest` all green and `:app:assembleDebug` succeeds.
- [ ] **Step 5:** Commit `feat(android): relay WebSocket transport and Bark pushes`.

---

### Task 4: Android relay extension, settings screen, room creation and pairing QR

**Files:**
- Create: `android/app/src/main/java/app/tether/relay/RelayExtension.kt`, `android/app/src/main/java/app/tether/ui/RelayActivity.kt`, test `android/app/src/test/java/app/tether/relay/RelayExtensionTest.kt`
- Modify: `android/app/src/main/java/app/tether/ext/PhoneExtensions.kt`, `android/app/src/main/java/app/tether/ui/SettingsActivity.kt` (entry row), `android/app/src/main/java/app/tether/ui/PairActivity.kt` (QR), `android/app/src/main/AndroidManifest.xml` (activity), `values/strings.xml`, `values-fa/strings.xml`

**Interfaces:**
- Consumes: Task 2/3 types; `TetherExtension`, `ExtensionSession.reply(message, JSONObject)`; `RelayClient.push`.
- Produces: extension id `x.online.ialphaw.relay`, types `x.online.ialphaw.relay.bark`, `x.online.ialphaw.relay.test`; `RelayRooms.create(http, baseUrl, enrollToken): Result<RelayConfig>` (POST `roomsUrl()` with `{room, phoneHash, clientHash}` and `Authorization: Bearer <enrollToken>`; 201 → success, else failure with the HTTP status in the message).

Behaviour:
- `.bark` request (has `id`): body `{device, key}`; device must match `^[A-Za-z0-9_-]{1,64}$`, key `^[A-Za-z0-9]{32}$`; valid → store both, reply `{ok:true}`; invalid → reply `{ok:false, error:"bad_device"|"bad_key"}`, nothing stored.
- `.test` request: `push(RelayPush.sms("Tether", "Test push from <device name>"), force = true, onResult)` → reply `{sent, status}`; if `push` returns false reply `{sent:false, status:0, error:"not_configured"}`.
- Settings › Relay (`RelayActivity`, same `Screen` base and widgets as `SettingsActivity`): URL field (default `RelayConfig.DEFAULT_URL`), enrollment-token field (password input, never stored), "Create room" (runs `RelayRooms.create` off the main thread, saves config, `app.relay.start()`), status rows (room = first 6 chars + "…", relay connected yes/no, iPhone online yes/no, Bark set up yes/no, last push), "Test push" button, "Remove room" (confirm dialog; `store.clear()`, `app.relay.stop()`). Refreshes on `app.relay.addListener`.
- `PairActivity.drawQr`: in link mode, when `RelayStore.config != null`, encode `code.link() + "&r=" + config.pairParam()`; the `tether1:` legacy form is unchanged.

- [ ] **Step 1: Failing tests** (`RelayExtensionTest`, JVM, fake session/prefs): valid `.bark` stores and replies `ok:true`; key of 31 chars replies `error:"bad_key"` and stores nothing; `.test` without config replies `error:"not_configured"`; `RelayRooms.create` against MockWebServer sends the right path, bearer and body (hashes = `sha256Hex` of the generated secrets) and maps 201/401.
- [ ] **Step 2–4:** Implement; `:app:testDebugUnitTest`, `:app:lintDebug`, `:app:assembleDebug` green.
- [ ] **Step 5:** Commit `feat(android): relay settings, room creation, Bark config extension`.

---

### Task 5: iOS — relay config in the pairing code (TetherCore)

**Files:**
- Create: `ios/TetherCore/Sources/TetherCore/RelayConfig.swift`
- Modify: `ios/TetherCore/Sources/TetherCore/Util.swift` (`PairingCode`)
- Test: `ios/TetherCore/Tests/TetherCoreTests/RelayConfigTests.swift` (match the existing test target's folder)

**Interfaces (Produces):**
```swift
public struct RelayConfig: Equatable, Sendable, Codable {
    public var baseURL: String; public var room: String; public var clientSecret: String
    /// "wss://<host[:port]>/v1/rooms/<room>/ws?role=client"; "ws://" for an http:// baseURL.
    public var webSocketURL: URL? { get }
    /// Parses base64url(utf8 "<baseURL>|<room>|<clientSecret>"); nil unless baseURL starts with http:// or https://,
    /// room is 22 and secret 43 base64url chars.
    public static func parse(param: String) -> RelayConfig?
}
extension PairingCode { public var relay: RelayConfig? }   // set by parse() from the r= query item of the link form
```
- Old codes (`tether1:` and links without `r`) parse exactly as before with `relay == nil`; `PairingCode` equality and `string`/`link` output unchanged.
- [ ] **Step 1:** Tests: round trip of a param produced the same way Android does (`base64url("https://bridge.ialphaw.online|" + 22×"r" + "|" + 43×"c")`), `webSocketURL` for https and `http://127.0.0.1:8787`, rejection of a 21-char room / `ftp://` URL, a full `tether://pair?c=…&r=…` link yields `relay != nil`, the existing pairing tests still pass.
- [ ] **Step 2–4:** Run with `docker run --rm -v "$PWD":/src -w /src swift:6.0 swift test --filter RelayConfigTests` then the full `swift test` in the same container (this Mac's Command Line Tools cannot link SwiftPM manifests).
- [ ] **Step 5:** Commit `feat(ios): relay config in pairing links`.

---

### Task 6: iOS — relay pipe in TetherLink (needs Xcode)

**Files:** Modify `ios/TetherCore/Sources/TetherCore/TetherLink.swift`; extend `IdentityStore` with `var relay: RelayConfig? { get set }` and update its conformers (Keychain store in the app, the Mac test tool, test fakes).

**Behaviour:**
- `pair(with:)` stores `code.relay` into `store.relay` (nil clears it).
- When `store.relay != nil`: `startIfReady` does not scan/connect over Bluetooth; it opens `URLSessionWebSocketTask` to `webSocketURL` with `Authorization: Bearer <clientSecret>` and receives in a loop.
  - Text `peer up:true` → `openTransport("relay")` (sends HELLO); `peer up:false` → `resetSession` + state `.searching` (wait for the next `up`). `pong` ignored.
  - Binary → `received(_:)` (existing path).
  - `write`/`flush`: when transport is `relay`, send `outBuffer` as one binary message and clear it (`audioBacklog` = pending sends × 2).
  - Socket error/close → `resetSession`, state `.searching`, reconnect with backoff 1, 2, 4 … 30 s; `appBecameActive()` and an `NWPathMonitor` path change reconnect at once.
  - `failAndRetry` in relay mode: cancel the socket and reconnect (instead of the BLE restart logic).
  - `{"t":"fg"}` sent on connect and every 10 s while `appIsActive` (new `public func setForeground(_ active: Bool)` called by the app on scene phase changes).
- Bluetooth code paths stay untouched when `store.relay == nil`.
- [ ] Verify: `xcodebuild -project ios/Tether.xcodeproj -scheme Tether -destination 'generic/platform=iOS Simulator' build` succeeds; a macOS `swift test` on TetherCore passes; live: the Mac test central (`examples/swift/MacCentral`) or a small script links to the deployed relay against the Android unit harness (controller check).
- [ ] Commit `feat(ios): relay transport in TetherLink`.

---

### Task 7: iOS — relay settings, Bark config and heartbeat (needs Xcode)

**Files:** `ios/Tether/Views/LinkViews.swift` (Relay section), `ios/Tether/Model/AppModel.swift` (extension client, scene phase → `link.setForeground`), `ios/Tether/App/TetherApp.swift` (scene phase), `ios/Tether/Resources/*.lproj/Localizable.strings` (en + fa).

**Behaviour:** Relay section shows relay status (relay connected, A52 online), a Bark device-key field, a generated 32-char key (stored in Keychain, Copy button, hint "Bark › Encryption › AES-256-CBC, paste this key"), "Send to Android phone" (`x.online.ialphaw.relay.bark` request, shows ok / error), "Test push" (`x.online.ialphaw.relay.test`, shows sent/status). `tether://open` opens the app with no other effect.
- [ ] Verify: Xcode build; UI checked in the simulator against the deployed relay.
- [ ] Commit `feat(ios): relay settings and Bark setup`.

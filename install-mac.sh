#!/bin/bash
set -e

echo "=================================================="
echo "      WebScrcpy Wi-Fi Bridge Installer (macOS)"
echo "=================================================="

# Detect Node.js
NODE_BIN=""
for path in "/opt/homebrew/bin/node" "/usr/local/bin/node" "$(which node 2>/dev/null)"; do
    if [ -n "$path" ] && [ -x "$path" ]; then
        NODE_BIN="$path"
        break
    fi
done

if [ -z "$NODE_BIN" ]; then
    echo "⚠️  Node.js was not found on your Mac."
    echo "Node.js is required to run the local Wi-Fi bridge."
    echo "Opening https://nodejs.org in your browser..."
    open "https://nodejs.org/en/download" 2>/dev/null || true
    echo ""
    echo "Please download and install Node.js (LTS), then run this command again."
    exit 1
fi

echo "✅ Node.js detected: $NODE_BIN"

# Prepare installation directory
INSTALL_DIR="$HOME/.webscrcpy"
mkdir -p "$INSTALL_DIR"

echo "📦 Setting up wifi-bridge.mjs..."
cat << 'MDNS_EOF' > "$INSTALL_DIR/mdns.mjs"
// Minimal multicast-DNS (mDNS) client for ADB discovery.
//
// Node's dns.resolveSrv() only talks to a unicast resolver, so it can never see
// Android's _adb._tcp / _adb-tls-pairing._tcp advertisements. This module sends
// real mDNS queries to 224.0.0.251:5353 and parses the answers, so we can find
// phones by name instead of asking the user to read an IP off the screen.
import dgram from 'node:dgram';
import os from 'node:os';

const MDNS_ADDR = '224.0.0.251';
const MDNS_PORT = 5353;

// ---------------------------------------------------------------- DNS encode

function encodeName(name) {
  const parts = String(name).replace(/\.$/, '').split('.').filter(Boolean);
  const out = [];
  for (const part of parts) {
    const buf = Buffer.from(part, 'utf8');
    out.push(Buffer.from([buf.length]), buf);
  }
  out.push(Buffer.from([0]));
  return Buffer.concat(out);
}

function buildQuery(name, type) {
  const header = Buffer.alloc(12);
  header.writeUInt16BE(0, 0); // transaction id
  header.writeUInt16BE(0, 2); // flags: standard query
  header.writeUInt16BE(1, 4); // qdcount
  const tail = Buffer.alloc(4);
  tail.writeUInt16BE(type, 0);
  tail.writeUInt16BE(1, 2); // class IN
  return Buffer.concat([header, encodeName(name), tail]);
}

// ---------------------------------------------------------------- DNS decode

function readName(buf, offset, depth = 0) {
  const labels = [];
  let pos = offset;
  let end = offset;
  let jumped = false;
  while (pos < buf.length && depth < 16) {
    const len = buf[pos];
    if (len === 0) {
      pos += 1;
      if (!jumped) end = pos;
      break;
    }
    if ((len & 0xc0) === 0xc0) {
      const ptr = ((len & 0x3f) << 8) | buf[pos + 1];
      if (!jumped) {
        end = pos + 2;
        jumped = true;
      }
      const sub = readName(buf, ptr, depth + 1);
      if (sub.name) labels.push(sub.name);
      pos = end;
      break;
    }
    labels.push(buf.subarray(pos + 1, pos + 1 + len).toString('utf8'));
    pos += 1 + len;
    if (!jumped) end = pos;
  }
  return { name: labels.filter(Boolean).join('.'), offset: end };
}

function parseTxt(buf) {
  const out = {};
  let i = 0;
  while (i < buf.length) {
    const len = buf[i];
    i += 1;
    if (!len || i + len > buf.length) break;
    const entry = buf.subarray(i, i + len).toString('utf8');
    i += len;
    const eq = entry.indexOf('=');
    if (eq === -1) out[entry] = '';
    else out[entry.slice(0, eq)] = entry.slice(eq + 1);
  }
  return out;
}

function parsePacket(buf) {
  if (buf.length < 12) return [];
  const qd = buf.readUInt16BE(4);
  const an = buf.readUInt16BE(6);
  const ns = buf.readUInt16BE(8);
  const ar = buf.readUInt16BE(10);

  let pos = 12;
  for (let i = 0; i < qd; i++) {
    const n = readName(buf, pos);
    pos = n.offset + 4;
  }

  const records = [];
  const total = an + ns + ar;
  for (let i = 0; i < total && pos < buf.length; i++) {
    const n = readName(buf, pos);
    pos = n.offset;
    if (pos + 10 > buf.length) break;
    const type = buf.readUInt16BE(pos);
    const ttl = buf.readUInt32BE(pos + 4);
    const rdlen = buf.readUInt16BE(pos + 8);
    const rdStart = pos + 10;
    const rdEnd = rdStart + rdlen;
    if (rdEnd > buf.length) break;

    const record = { name: n.name, type, ttl };
    if (type === 12) {
      // PTR
      record.data = readName(buf, rdStart).name;
    } else if (type === 33) {
      // SRV
      record.port = buf.readUInt16BE(rdStart + 4);
      record.target = readName(buf, rdStart + 6).name;
    } else if (type === 1) {
      // A
      if (rdlen === 4) record.data = `${buf[rdStart]}.${buf[rdStart + 1]}.${buf[rdStart + 2]}.${buf[rdStart + 3]}`;
    } else if (type === 28) {
      // AAAA
      if (rdlen === 16) {
        const groups = [];
        for (let g = 0; g < 16; g += 2) groups.push(buf.readUInt16BE(rdStart + g).toString(16));
        record.data = groups.join(':');
      }
    } else if (type === 16) {
      // TXT
      record.txt = parseTxt(buf.subarray(rdStart, rdEnd));
    }
    records.push(record);
    pos = rdEnd;
  }
  return records;
}

// ---------------------------------------------------------------- discovery

function localAddresses() {
  const out = new Set();
  for (const list of Object.values(os.networkInterfaces())) {
    for (const iface of list || []) {
      if (iface.family === 'IPv4' && !iface.internal) out.add(iface.address);
    }
  }
  return out;
}

/**
 * Browse mDNS for ADB services.
 * @param {object} [opts]
 * @param {number} [opts.timeoutMs=1500]
 * @param {string[]} [opts.services]
 * @returns {Promise<Array<{name:string,host:string,port:number,serial?:string,kind:'connect'|'pairing'}>>}
 */
export function discoverAdb(opts = {}) {
  const timeoutMs = opts.timeoutMs ?? 1500;
  const services = opts.services ?? ['_adb._tcp.local', '_adb-tls-connect._tcp.local', '_adb-tls-pairing._tcp.local'];

  return new Promise((resolve) => {
    let socket;
    try {
      socket = dgram.createSocket({ type: 'udp4', reuseAddr: true });
    } catch {
      resolve([]);
      return;
    }

    const records = [];
    let done = false;
    let active = socket;
    const finish = () => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      if (retries) clearInterval(retries);
      try { active.close(); } catch {}
      resolve(assemble(records));
    };
    const timer = setTimeout(finish, timeoutMs);

    const onMessage = (msg) => {
      try { for (const rec of parsePacket(msg)) records.push(rec); } catch {}
    };
    const ask = (sock) => {
      try {
        sock.setMulticastTTL(255);
        sock.addMembership(MDNS_ADDR);
      } catch {}
      for (const svc of services) sock.send(buildQuery(svc, 12), MDNS_PORT, MDNS_ADDR, () => {});
    };

    // A single query is unreliable: Android's responder frequently drops the
    // first packet from an unknown source, so the same scan that works
    // standalone returns nothing when it runs inside a long-lived process.
    // Repeat the query on a short cadence and keep the socket open.
    let retries;
    const startAsking = (sock) => {
      ask(sock);
      let elapsed = 0;
      const step = 400;
      retries = setInterval(() => {
        elapsed += step;
        if (elapsed >= timeoutMs - 100) {
          clearInterval(retries);
          return;
        }
        ask(sock);
      }, step);
    };

    socket.on('error', () => {
      // 5353 taken and not shareable — retry once from an ephemeral port.
      if (done) return;
      try { socket.close(); } catch {}
      const retry = dgram.createSocket({ type: 'udp4' });
      active = retry;
      retry.on('error', finish);
      retry.on('message', onMessage);
      retry.bind(0, () => startAsking(retry));
    });
    socket.on('message', onMessage);
    // Android's mDNS responder only answers queries that originate from the
    // mDNS port itself, so bind 5353 (reuseAddr lets us share it with the OS).
    socket.bind(MDNS_PORT, () => startAsking(socket));
  });
}

function assemble(records) {
  const ptrs = records.filter((r) => r.type === 12);
  const srvs = records.filter((r) => r.type === 33);
  const addrs = new Map();
  for (const r of records) {
    if ((r.type === 1 || r.type === 28) && r.data) addrs.set(r.name.toLowerCase(), r.data);
  }
  const txts = new Map();
  for (const r of records) if (r.type === 16 && r.txt) txts.set(r.name.toLowerCase(), r.txt);

  const lan = localAddresses();
  const devices = [];
  const seen = new Set();

  for (const ptr of ptrs) {
    const instance = ptr.data;
    if (!instance) continue;
    const srv = srvs.find((s) => s.name.toLowerCase() === instance.toLowerCase());
    if (!srv) continue;
    const host = addrs.get(String(srv.target || '').toLowerCase());
    if (!host) continue;
    // Skip ourselves and loopback.
    if (lan.has(host) || host.startsWith('127.') || host === '0.0.0.0') continue;

    const txt = txts.get(instance.toLowerCase()) || {};
    const key = `${host}:${srv.port}`;
    if (seen.has(key)) continue;
    seen.add(key);

    const kind = /pairing/i.test(ptr.name || '') ? 'pairing' : 'connect';
    devices.push({
      name: txt.given_name || txt.name || instance.split('.').pop() || host,
      host,
      port: srv.port,
      serial: txt.serial,
      model: txt.name,
      kind,
      service: ptr.name,
    });
  }
  return devices;
}
MDNS_EOF

cat << 'BRIDGE_EOF' > "$INSTALL_DIR/wifi-bridge.mjs"
import fs from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import net from 'node:net';
import crypto from 'node:crypto';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { execSync, execFile, execFileSync, spawn, spawnSync } from 'node:child_process';
import os from 'node:os';
import { discoverAdb } from './mdns.mjs';

const port = Number(process.env.WIFI_BRIDGE_PORT || 8765);
const securePort = Number(process.env.WIFI_BRIDGE_TLS_PORT || 8766);
const lanShare = process.env.WIFI_BRIDGE_LAN_SHARE === '1';
const certDir = path.join(path.dirname(fileURLToPath(import.meta.url)), 'wifi-bridge-certs');

function allowedOrigin(origin) {
  if (!origin || origin === 'null') return true;
  let url;
  try { url = new URL(origin); } catch { return false; }
  if (url.protocol === 'file:') return true;
  const local = url.hostname === 'localhost' || url.hostname === '127.0.0.1';
  if ((url.protocol === 'http:' || url.protocol === 'https:') && local) return true;
  if (url.origin === 'https://webscrcpy.vercel.app') return true;
  return false;
}

function isLoopback(request) {
  return ['127.0.0.1', '::1', '::ffff:127.0.0.1'].includes(request.socket.remoteAddress);
}

function isSameOrigin(request) {
  const origin = request.headers.origin;
  const base = `${request.socket.encrypted ? 'https' : 'http'}://${request.headers.host}`;
  let host;
  try { host = new URL(base).hostname; } catch { return false; }
  return (host === 'localhost' || host === '[::1]' || isLanAddress(host)) && (!origin || origin === base);
}

function isLanAddress(host) {
  const kind = net.isIP(host);
  if (kind === 4) {
    const [a, b] = host.split('.').map(Number);
    if (a === 10 || a === 127) return true;
    if (a === 192 && b === 168) return true;
    if (a === 172 && b >= 16 && b <= 31) return true;
    if (a === 169 && b === 254) return true;
    // Tailscale / CGNAT 100.64.0.0/10
    if (a === 100 && b >= 64 && b <= 127) return true;
    return false;
  }
  if (kind === 6) {
    const lower = host.toLowerCase();
    return lower === '::1' || lower.startsWith('fc') || lower.startsWith('fd') || lower.startsWith('fe80:');
  }
  return false;
}

function frameReader(socket, head = Buffer.alloc(0)) {
  let buffer = head.length ? Buffer.from(head) : Buffer.alloc(0);
  const waiters = [];
  let failed = null;
  const pump = () => {
    while (waiters.length && buffer.length >= waiters[0].size) {
      const waiter = waiters.shift();
      const out = Buffer.from(buffer.subarray(0, waiter.size));
      buffer = buffer.subarray(waiter.size);
      waiter.resolve(out);
    }
  };
  const fail = (err) => {
    failed = err;
    while (waiters.length) waiters.shift().reject(err);
  };
  socket.on('data', (chunk) => {
    buffer = buffer.length ? Buffer.concat([buffer, chunk]) : chunk;
    pump();
  });
  socket.on('close', () => fail(new Error('closed')));
  socket.on('error', fail);
  return function readExact(size) {
    if (failed) return Promise.reject(failed);
    if (buffer.length >= size) {
      const out = Buffer.from(buffer.subarray(0, size));
      buffer = buffer.subarray(size);
      return Promise.resolve(out);
    }
    return new Promise((resolve, reject) => waiters.push({ size, resolve, reject }));
  };
}

async function readFrame(readExact) {
  const head = await readExact(2);
  const opcode = head[0] & 0x0f;
  let length = head[1] & 0x7f;
  if (length === 126) length = (await readExact(2)).readUInt16BE(0);
  else if (length === 127) length = Number((await readExact(8)).readBigUInt64BE(0));
  const mask = head[1] & 0x80 ? await readExact(4) : null;
  const payload = length ? await readExact(length) : Buffer.alloc(0);
  if (mask) {
    for (let i = 0; i < payload.length; i++) payload[i] ^= mask[i & 3];
  }
  return { opcode, payload };
}

function sendFrame(socket, opcode, payload = Buffer.alloc(0)) {
  const data = Buffer.isBuffer(payload) ? payload : Buffer.from(payload);
  let header;
  if (data.length < 126) {
    header = Buffer.from([0x80 | opcode, data.length]);
  } else if (data.length < 65536) {
    header = Buffer.alloc(4);
    header[0] = 0x80 | opcode;
    header[1] = 126;
    header.writeUInt16BE(data.length, 2);
  } else {
    header = Buffer.alloc(10);
    header[0] = 0x80 | opcode;
    header[1] = 127;
    header.writeBigUInt64BE(BigInt(data.length), 2);
  }
  socket.write(header);
  if (data.length) socket.write(data);
}

function accept(socket, tcp, readExact) {
  let open = true;
  const stop = () => {
    if (!open) return;
    open = false;
    socket.destroy();
    tcp.destroy();
  };
  tcp.on('data', (chunk) => {
    if (open) sendFrame(socket, 0x2, chunk);
  });
  tcp.on('close', stop);
  tcp.on('error', stop);
  socket.on('close', stop);
  socket.on('error', stop);
  (async () => {
    try {
      while (open) {
        const { opcode, payload } = await readFrame(readExact);
        if (opcode === 0x8) break;
        if (opcode === 0x9) {
          sendFrame(socket, 0xA, payload);
          continue;
        }
        if (opcode === 0x2 || opcode === 0x0) tcp.write(payload);
      }
    } catch {}
    stop();
  })();
}

// ---------------------------------------------------------------- adb helpers

// Locate the adb binary. GUI/launchd processes get a minimal PATH, so probe the
// usual install locations instead of trusting PATH alone.
let adbPathCache;
function findAdb() {
  if (adbPathCache !== undefined) return adbPathCache;
  const exe = process.platform === 'win32' ? 'adb.exe' : 'adb';
  const fromPath = String(process.env.PATH || '').split(path.delimiter).filter(Boolean)
    .map((dir) => path.join(dir, exe));
  const home = os.homedir();
  const candidates = [
    process.env.ADB_PATH,
    ...fromPath,
    '/opt/homebrew/bin/adb',
    '/usr/local/bin/adb',
    '/usr/bin/adb',
    path.join(home, 'homebrew/bin/adb'),
    path.join(home, 'Library/Android/sdk/platform-tools/adb'),
    path.join(home, 'Android/Sdk/platform-tools/adb'),
    process.env.LOCALAPPDATA && path.join(process.env.LOCALAPPDATA, 'Android/Sdk/platform-tools/adb.exe'),
    process.env.USERPROFILE && path.join(process.env.USERPROFILE, 'AppData/Local/Android/Sdk/platform-tools/adb.exe'),
    process.env.ProgramFiles && path.join(process.env.ProgramFiles, 'Android/platform-tools/adb.exe'),
    'C:\\Android\\platform-tools\\adb.exe',
  ].filter(Boolean);
  for (const candidate of candidates) {
    try {
      execFileSync(candidate, ['version'], { stdio: 'ignore', timeout: 5000 });
      adbPathCache = candidate;
      return candidate;
    } catch {}
  }
  adbPathCache = null;
  return null;
}

function runAdb(bin, args, timeout = 15000) {
  return new Promise((resolve) => {
    execFile(bin, args, { timeout, maxBuffer: 1024 * 1024 }, (err, stdout, stderr) => {
      resolve({ ok: !err, stdout: String(stdout || ''), stderr: String(stderr || '') });
    });
  });
}

// Cache discovery briefly so a page load does not trigger a query storm.
let mdnsCache = { at: 0, devices: [] };
async function mdnsDiscover(force = false) {
  const now = Date.now();
  if (!force && mdnsCache.at && now - mdnsCache.at < 4000) return mdnsCache.devices;
  let devices = [];
  try {
    devices = await discoverAdb({ timeoutMs: 2500 });
  } catch {}
  // Only cache successful scans. Caching an empty result makes a single
  // dropped query look like "no phones nearby" for the next few seconds.
  if (devices.length) mdnsCache = { at: Date.now(), devices };
  return devices;
}

async function onRequest(request, response) {
  const origin = request.headers.origin || '';
  const pathname = request.url.split('?')[0];
  const shareRoute = pathname === '/share' || pathname.startsWith('/share/');
  const privileged = /^\/(?:discover|probe|devices|pair|screen)/.test(pathname) && pathname !== '/second-screen.html' && pathname !== '/second-screen.sh';
  if ((privileged && !isLoopback(request)) || (shareRoute && ((!lanShare && !isLoopback(request)) || !isSameOrigin(request)))) {
    response.writeHead(403, { 'content-type': 'application/json', 'cache-control': 'no-store' });
    response.end(JSON.stringify({ ok: false, message: shareRoute ? 'Open Share directly on the bridge. LAN Share must be enabled on the host.' : 'This feature is only available through the local bridge or USB tunnel.' }));
    return;
  }
  if (request.method === 'OPTIONS' || request.headers['access-control-request-private-network']) {
    response.writeHead(204, {
      'Access-Control-Allow-Origin': allowedOrigin(origin) ? origin : 'null',
      'Access-Control-Allow-Methods': 'GET, OPTIONS',
      'Access-Control-Allow-Headers': '*',
      'Access-Control-Allow-Private-Network': 'true',
      'Vary': 'Origin',
    });
    response.end();
    return;
  }
  if (privileged) {
    // These endpoints make the bridge dial arbitrary hosts: refuse any origin that
    // is not the app, otherwise a random website could use this Mac as a scanner.
    if (!allowedOrigin(origin)) {
      response.writeHead(403, { 'content-type': 'application/json', 'Vary': 'Origin' });
      response.end(JSON.stringify({ ok: false, message: 'Origin not allowed.' }));
      return;
    }
  }
  const replyJson = (status, body) => {
    response.writeHead(status, {
      'content-type': 'application/json',
      'Access-Control-Allow-Origin': allowedOrigin(origin) ? (origin || '*') : 'null',
      'Vary': 'Origin',
      'Cache-Control': 'no-store',
    });
    response.end(JSON.stringify(body));
  };

  if (request.method === 'GET' && pathname === '/health') {
    replyJson(200, { ok: true });
    return;
  }

  // ---------------------------------------------------------------- share
  // Clipboard/file exchange between this Mac and whatever opened the app
  // (phone over USB, another computer over Tailscale/LAN). Items live in
  // memory, capped, and expire after 24h so nothing lingers.
  if (shareRoute) {
    return handleShare(request, response, replyJson);
  }

  // List every phone this Mac can see over mDNS. This is what lets the app
  // connect without the user ever reading an IP off the phone screen.
  if (request.method === 'GET' && request.url.startsWith('/devices')) {
    const query = new URL(request.url, 'http://localhost').searchParams;
    const devices = await mdnsDiscover(query.get('refresh') === '1');
    replyJson(200, {
      ok: true,
      devices: devices.map((d) => ({
        name: d.name,
        host: d.host,
        port: d.port,
        serial: d.serial || null,
        model: d.model || null,
        kind: d.kind,
      })),
    });
    return;
  }

  if (request.method === 'GET' && request.url.startsWith('/discover')) {
    const query = new URL(request.url, 'http://localhost').searchParams;
    const host = String(query.get('host') || '');
    const reply = replyJson;
    if (!isLanAddress(host)) {
      reply(400, { ok: false, message: 'Invalid host.' });
      return;
    }
    // 1) mDNS: Android broadcasts Wireless Debugging services. Fast path.
    const mdns = await mdnsDiscover();
    const mdnsDevices = mdns.map((d) => ({ name: d.name, host: d.host, port: d.port, serial: d.serial || null }));
    const quick = mdns.filter((m) => m.host === host).map((m) => m.port);
    if (quick.length) {
      reply(200, { ok: true, host, ports: quick.sort((a, b) => a - b), source: 'mdns', devices: mdnsDevices });
      return;
    }
    // 2) Probe 5555 plus the range Android uses for Wireless Debugging.
    const ports = [5555];
    for (let p = 30000; p <= 50000; p += 1) ports.push(p);
    const open = [];
    const probe = (port) => new Promise((resolve) => {
      const s = net.connect({ host, port });
      const done = (hit) => {
        s.destroy();
        if (hit) open.push(port);
        resolve();
      };
      const t = setTimeout(() => done(false), 1200);
      s.once('connect', () => { clearTimeout(t); done(true); });
      s.once('error', () => { clearTimeout(t); done(false); });
    });
    const batch = 512;
    for (let i = 0; i < ports.length; i += batch) {
      await Promise.all(ports.slice(i, i + batch).map(probe));
      if (open.length) break; // first live port is enough
    }
    reply(200, { ok: true, host, ports: open.sort((a, b) => a - b), source: 'sweep', devices: mdnsDevices });
    return;
  }
  // Pair with a phone using its 6-digit code. The bridge runs `adb pair` for
  // you, so pairing never requires copying a command into Terminal.
  if (request.method === 'GET' && request.url.startsWith('/pair')) {
    const query = new URL(request.url, 'http://localhost').searchParams;
    const host = String(query.get('host') || '');
    const remotePort = Number(query.get('port'));
    const code = String(query.get('code') || '').replace(/\D/g, '');
    if (!isLanAddress(host) || !Number.isInteger(remotePort) || remotePort < 1 || remotePort > 65535) {
      replyJson(400, { ok: false, message: 'Enter the pairing address shown on the phone (e.g. 192.168.1.10:37123).' });
      return;
    }
    if (!/^\d{6}$/.test(code)) {
      replyJson(400, { ok: false, message: 'The pairing code must be 6 digits.' });
      return;
    }
    const adb = findAdb();
    if (!adb) {
      replyJson(200, {
        ok: false,
        needsAdb: true,
        message: 'adb was not found. Install it with "brew install android-platform-tools", then retry.',
      });
      return;
    }
    const result = await runAdb(adb, ['pair', `${host}:${remotePort}`, code], 25000);
    // adb pair starts the daemon, which would block WebUSB mirroring later.
    // Stop it again so the browser can take over the device.
    await runAdb(adb, ['kill-server'], 8000);
    const output = `${result.stdout}${result.stderr}`.trim();
    const ok = /Successfully paired/i.test(output);
    replyJson(200, {
      ok,
      output,
      message: ok
        ? 'Paired. Now tap Connect — the port was found automatically.'
        : output || 'Pairing failed. Check the code and that both devices are on the same network.',
    });
    return;
  }

  if (request.method === 'GET' && request.url.startsWith('/probe')) {
    const query = new URL(request.url, 'http://localhost').searchParams;
    const host = String(query.get('host') || '');
    const remotePort = Number(query.get('port'));
    const reply = (status, body) => {
      response.writeHead(status, {
        'content-type': 'application/json',
        'Access-Control-Allow-Origin': allowedOrigin(origin) ? (origin || '*') : 'null',
        'Vary': 'Origin',
      });
      response.end(JSON.stringify(body));
    };
    if (!isLanAddress(host) || !Number.isInteger(remotePort) || remotePort < 1 || remotePort > 65535) {
      reply(400, { ok: false, reason: 'invalid', message: 'Invalid host/port.' });
      return;
    }
    const sock = net.connect({ host, port: remotePort });
    const finish = (result) => {
      sock.destroy();
      reply(200, result);
    };
    const timer = setTimeout(() => finish({ ok: false, reason: 'timeout', message: `${host}:${remotePort} timed out.` }), 4000);
    sock.once('connect', () => { clearTimeout(timer); finish({ ok: true, reason: 'open', message: `${host}:${remotePort} is listening.` }); });
    sock.once('error', (err) => {
      clearTimeout(timer);
      const code = err?.code || 'failed';
      const reason = code === 'ECONNREFUSED' ? 'refused' : code === 'EHOSTUNREACH' || code === 'ENETUNREACH' ? 'unreachable' : 'error';
      finish({ ok: false, reason, code, message: `${host}:${remotePort} ${code}.` });
    });
    return;
  }
  // Serve the app's own page at / so the bridge is a usable origin for
  // second-screen mode and local testing without a separate web server.
  if (request.method === 'GET' && (request.url === '/' || request.url.startsWith('/?'))) {
    const pagePath = path.join(path.dirname(fileURLToPath(import.meta.url)), 'index.html');
    if (fs.existsSync(pagePath)) {
      response.writeHead(200, { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store' });
      response.end(fs.readFileSync(pagePath, 'utf8').replace('<head>', '<head><meta name="webscrcpy-bridge">'));
      return;
    }
  }

  // Serve the app.js module referenced by index.html.
  if (request.method === 'GET' && (request.url === '/app.js' || request.url.startsWith('/app.js?'))) {
    const jsPath = path.join(path.dirname(fileURLToPath(import.meta.url)), 'app.js');
    if (fs.existsSync(jsPath)) {
      response.writeHead(200, { 'content-type': 'text/javascript; charset=utf-8', 'cache-control': 'no-store' });
      response.end(fs.readFileSync(jsPath));
      return;
    }
  }

  // Serve the remaining assets the app's origin needs: the ADB/scrcpy module
  // bundle and the scrcpy server binary pushed to the phone. Without these the
  // page loads but every module import fails and no handler ever attaches.
  if (request.method === 'GET' && (request.url === '/tango-bundle.js' || request.url.startsWith('/tango-bundle.js?'))) {
    const bundlePath = path.join(path.dirname(fileURLToPath(import.meta.url)), 'tango-bundle.js');
    if (fs.existsSync(bundlePath)) {
      response.writeHead(200, { 'content-type': 'text/javascript; charset=utf-8', 'cache-control': 'no-store' });
      response.end(fs.readFileSync(bundlePath));
      return;
    }
  }
  if (request.method === 'GET' && (request.url === '/scrcpy-server-v3.3.3' || request.url.startsWith('/scrcpy-server-v3.3.3?'))) {
    const serverPath = path.join(path.dirname(fileURLToPath(import.meta.url)), 'scrcpy-server-v3.3.3');
    if (fs.existsSync(serverPath)) {
      response.writeHead(200, { 'content-type': 'application/octet-stream', 'cache-control': 'no-store' });
      response.end(fs.readFileSync(serverPath));
      return;
    }
  }

  // Serve the second-screen launcher from the bridge so the copy-paste command
  // works against 127.0.0.1 without waiting for a deploy.
  if (request.method === 'GET' && (request.url === '/second-screen.sh' || request.url.startsWith('/second-screen.sh?'))) {
    const scriptPath = path.join(path.dirname(fileURLToPath(import.meta.url)), 'second-screen.sh');
    if (!fs.existsSync(scriptPath)) {
      response.writeHead(404, { 'content-type': 'text/plain' });
      response.end('second-screen.sh is missing.\n');
      return;
    }
    response.writeHead(200, {
      'content-type': 'text/x-shellscript; charset=utf-8',
      'cache-control': 'no-store',
    });
    response.end(fs.readFileSync(scriptPath));
    return;
  }

  // Serve the second-screen page from the bridge so the tablet needs nothing
  // but the cable: http://127.0.0.1:8765/second-screen.html
  if (request.method === 'GET' && (request.url === '/second-screen.html' || request.url.startsWith('/second-screen.html?'))) {
    const pagePath = path.join(path.dirname(fileURLToPath(import.meta.url)), 'second-screen.html');
    if (!fs.existsSync(pagePath)) {
      response.writeHead(404, { 'content-type': 'text/plain' });
      response.end('second-screen.html is missing.\n');
      return;
    }
    response.writeHead(200, {
      'content-type': 'text/html; charset=utf-8',
      'cache-control': 'no-store',
    });
    response.end(fs.readFileSync(pagePath));
    return;
  }

  // Stream the Mac's display as fragmented MP4 for second-screen mode.
  if (request.method === 'GET' && request.url.startsWith('/screen')) {
    if (!SECOND_SCREEN_SUPPORTED) {
      response.writeHead(501, {
        'content-type': 'application/json',
        'cache-control': 'no-store',
        'access-control-allow-origin': allowedOrigin(origin) ? (origin || '*') : 'null',
        'vary': 'Origin',
      });
      response.end(JSON.stringify({
        ok: false,
        message: 'Second-screen mode is currently macOS only.',
      }));
      return;
    }
  }

  if (request.method === 'GET' && request.url.startsWith('/screen/permissions')) {
    response.writeHead(200, {
      'content-type': 'application/json',
      'cache-control': 'no-store',
      'access-control-allow-origin': allowedOrigin(origin) ? (origin || '*') : 'null',
      'vary': 'Origin',
    });
    response.end(JSON.stringify({ ok: true, ...screenPermissions() }));
    return;
  }

  if (request.method === 'GET' && request.url.startsWith('/screen')) {
    const query = new URL(request.url, 'http://localhost').searchParams;
    startScreenStream(response, query, origin);
    return;
  }

  response.writeHead(404, { 'content-type': 'text/plain' });
  response.end('Not found\n');
}

// ---------------------------------------------------------------- second screen
// Second-screen mode drives macOS-only capture (AVFoundation) and input
// (CoreGraphics), so it is only offered on Darwin.
const SECOND_SCREEN_SUPPORTED = process.platform === 'darwin';

// Stream this Mac's display to a tablet/phone over USB (adb reverse) so it can
// act as a second monitor. Capture and encoding run in a Python helper that
// drives ffmpeg; this process only relays bytes and forwards input events.

const SECOND_SCREEN_STREAM = path.join(path.dirname(fileURLToPath(import.meta.url)), 'second-screen-stream.py');
const SECOND_SCREEN_INPUT = path.join(path.dirname(fileURLToPath(import.meta.url)), 'second-screen-input.py');

let streamProc = null;
let streamStartedAt = 0;
let inputProc = null;

function pythonBin() {
  for (const candidate of [
    process.env.PYTHON,
    '/opt/homebrew/bin/python3',
    '/usr/local/bin/python3',
    '/usr/bin/python3',
  ]) {
    if (!candidate) continue;
    try {
      execFileSync(candidate, ['--version'], { stdio: 'ignore', timeout: 5000 });
      return candidate;
    } catch {}
  }
  return null;
}

// Stop the active capture and wait for it to actually exit. ffmpeg holds the
// AVFoundation screen device exclusively: starting a second capture before the
// first releases it makes ffmpeg report a bogus "Selected pixel format
// (yuv420p) is not supported by the input device" and emit zero bytes.
function stopStream() {
  return new Promise((resolve) => {
    const child = streamProc;
    streamProc = null;
    if (!child) {
      resolve();
      return;
    }
    let settled = false;
    const done = () => {
      if (settled) return;
      settled = true;
      resolve();
    };
    // It may already be gone (the tablet closed its tab a moment ago).
    if (child.exitCode !== null || child.signalCode !== null) {
      done();
      return;
    }
    child.once('exit', done);
    // SIGTERM only: the wrapper forwards it to its own process group so ffmpeg
    // dies too. SIGKILL would strand ffmpeg holding the screen device.
    try { child.kill('SIGTERM'); } catch {}
    setTimeout(done, 5000);
  });
}

function captureProcesses() {
  try {
    const out = execFileSync('pgrep', ['-f', 'avfoundation.*-i 2:none'], {
      encoding: 'utf8', timeout: 5000,
    });
    return out.split('\n').map((s) => s.trim()).filter(Boolean);
  } catch {
    return [];
  }
}

// Wait until nothing holds the screen capture device. Cleans up stragglers from
// a crashed or reloaded session, which would otherwise break the new capture.
async function waitForCaptureFree(timeoutMs = 6000) {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const pids = captureProcesses();
    if (!pids.length) {
      // The device is released a moment after the process disappears.
      await new Promise((r) => setTimeout(r, 250));
      if (!captureProcesses().length) return true;
    }
    for (const pid of pids) {
      try { process.kill(Number(pid), 'SIGTERM'); } catch {}
    }
    if (Date.now() > deadline) return false;
    await new Promise((r) => setTimeout(r, 300));
  }
}

async function startScreenStream(response, query, origin) {
  const py = pythonBin();
  if (!py) {
    response.writeHead(500, { 'content-type': 'application/json' });
    response.end(JSON.stringify({ ok: false, message: 'python3 not found.' }));
    return;
  }
  if (!fs.existsSync(SECOND_SCREEN_STREAM)) {
    response.writeHead(500, { 'content-type': 'application/json' });
    response.end(JSON.stringify({ ok: false, message: 'second-screen-stream.py is missing.' }));
    return;
  }

  // One capture at a time: two ffmpeg screen grabs would fight over the device.
  await stopStream();
  if (!(await waitForCaptureFree())) {
    console.error('[screen] capture device still busy; starting anyway');
  }

  const args = [
    SECOND_SCREEN_STREAM,
    '--fps', String(Math.min(Math.max(Number(query.get('fps')) || 30, 5), 60)),
    '--width', String(Math.min(Math.max(Number(query.get('width')) || 1920, 480), 3840)),
    '--bitrate', String(query.get('bitrate') || '8M'),
  ];

  const child = spawn(py, args, { stdio: ['ignore', 'pipe', 'pipe'] });
  streamProc = child;
  streamStartedAt = Date.now();
  let bytes = 0;

  response.writeHead(200, {
    'content-type': 'video/mp4',
    'cache-control': 'no-store',
    'access-control-allow-origin': allowedOrigin(origin) ? (origin || '*') : 'null',
    'vary': 'Origin',
  });

  child.stdout.on('data', (chunk) => {
    bytes += chunk.length;
    if (!response.write(chunk)) {
      // Backpressure: pause until the client drains, otherwise a slow tablet
      // makes the pipe buffer balloon.
      child.stdout.pause();
      response.once('drain', () => child.stdout.resume());
    }
  });

  child.stderr.on('data', (chunk) => {
    const text = chunk.toString().trim();
    if (text) console.error('[screen]', text.split('\n').slice(-2).join(' '));
  });

  const stop = () => {
    try { child.kill('SIGTERM'); } catch {}
    if (streamProc === child) streamProc = null;
  };
  child.on('exit', (code) => {
    console.log(`[screen] capture stopped (code ${code}) after ${((Date.now() - streamStartedAt) / 1000).toFixed(1)}s, ${(bytes / 1048576).toFixed(1)}MB`);
    if (streamProc === child) streamProc = null;
    try { response.end(); } catch {}
  });
  // The tablet closing the tab must stop capture immediately.
  response.on('close', stop);
  response.on('error', stop);
}

// Report the two macOS permissions second-screen mode needs, so the tablet can
// show a clear instruction instead of silently doing nothing.
function screenPermissions() {
  const py = pythonBin();
  const result = {
    accessibility: false,
    screenRecording: false,
    helper: process.execPath,
    python: py,
  };
  if (py) {
    try {
      const out = execFileSync(py, ['-c', [
        'import ctypes,ctypes.util',
        'cg=ctypes.cdll.LoadLibrary(ctypes.util.find_library("ApplicationServices"))',
        'cg.AXIsProcessTrusted.restype=ctypes.c_bool',
        'print(cg.AXIsProcessTrusted())',
      ].join('\n')], { encoding: 'utf8', timeout: 8000 }).trim();
      result.accessibility = out.endsWith('True');
    } catch {}
  }
  // Screen recording: ffmpeg lists the capture device only if it may read it.
  // Note: the device list goes to stderr, not stdout.
  try {
    const ffmpeg = findFfmpeg();
    if (ffmpeg) {
      const probe = spawnSync(ffmpeg, ['-hide_banner', '-f', 'avfoundation',
        '-list_devices', 'true', '-i', ''], { encoding: 'utf8', timeout: 15000 });
      const text = `${probe.stderr || ''}${probe.stdout || ''}`;
      result.screenRecording = text.includes('Capture screen');
    }
  } catch {}
  return result;
}

function findFfmpeg() {
  for (const candidate of [
    '/opt/homebrew/bin/ffmpeg',
    '/usr/local/bin/ffmpeg',
    path.join(os.homedir(), 'homebrew', 'bin', 'ffmpeg'),
    '/usr/bin/ffmpeg',
  ]) {
    if (fs.existsSync(candidate)) return candidate;
  }
  return null;
}

// Bridge the tablet's pointer/keyboard to the Mac via the Python injector.
function startScreenInput(request, socket, head) {
  const py = pythonBin();
  if (!py || !fs.existsSync(SECOND_SCREEN_INPUT)) {
    socket.write('HTTP/1.1 500 Internal Server Error\r\n\r\n');
    socket.destroy();
    return;
  }
  // Single injector process: it owns stdin for the whole session.
  if (inputProc) {
    try { inputProc.kill('SIGTERM'); } catch {}
    inputProc = null;
  }
  const child = spawn(py, [SECOND_SCREEN_INPUT], { stdio: ['pipe', 'pipe', 'pipe'] });
  inputProc = child;

  child.stdout.on('data', (chunk) => {
    const text = chunk.toString().trim();
    if (text) console.log('[input]', text);
  });
  child.stderr.on('data', (chunk) => {
    const text = chunk.toString().trim();
    if (text) console.error('[input]', text.split('\n').slice(-2).join(' '));
  });
  child.on('exit', () => { if (inputProc === child) inputProc = null; });

  // Reuse the relay's frame reader: text frames carry one JSON command each.
  const readExact = frameReader(socket, head);
  (async () => {
    try {
      for (;;) {
        const frame = await readFrame(readExact);
        if (frame.opcode === 0x8) break;          // close
        if (frame.opcode === 0x9) continue;       // ping
        if (frame.opcode !== 0x1) continue;       // only text carries commands
        const line = frame.payload.toString('utf8');
        if (line === 'bye') break;
        try { child.stdin.write(line + '\n'); } catch {}
      }
    } catch {}
    try { child.stdin.end(); } catch {}
    try { socket.end(); } catch {}
  })();

  const stop = () => {
    try { child.kill('SIGTERM'); } catch {}
    if (inputProc === child) inputProc = null;
  };
  socket.on('close', stop);
  socket.on('error', stop);
}

// ---------------------------------------------------------------- share
// In-memory clipboard/file exchange. Text items are capped, files are streamed
// to disk under a size cap, everything expires after a day.
const SHARE_MAX_TEXT = 1 * 1024 * 1024;        // 1 MB of text per item
const SHARE_MAX_FILE = 500 * 1024 * 1024;      // 500 MB per file
const SHARE_MAX_TOTAL = 1024 * 1024 * 1024;    // 1 GB across everything
const SHARE_TTL_MS = 24 * 60 * 60 * 1000;      // expire after a day
const shareDir = fs.mkdtempSync(path.join(os.tmpdir(), 'webscrcpy-share-'));
const shareItems = new Map(); // id -> {kind, name, text?, file?, size, mime, at}
let shareSeq = 0;

function shareTotalBytes() {
  let total = 0;
  for (const item of shareItems.values()) total += item.size;
  return total;
}

function shareSweep() {
  const now = Date.now();
  for (const [id, item] of shareItems) {
    if (now - item.at > SHARE_TTL_MS) {
      if (item.file) fs.rm(item.file, { force: true }, () => {});
      shareItems.delete(id);
    }
  }
}

function handleShare(request, response, replyJson) {
  const url = new URL(request.url, 'http://localhost');
  const pathname = url.pathname;
  const method = request.method;

  // List everything currently shared.
  if (method === 'GET' && pathname === '/share') {
    shareSweep();
    replyJson(200, {
      ok: true,
      items: [...shareItems.entries()].map(([id, item]) => ({
        id, kind: item.kind, name: item.name, size: item.size,
        mime: item.mime, at: item.at,
      })),
    });
    return;
  }

  shareSweep();
  // Download: /share/<id> for files, /share/<id>/raw for raw text.
  const downloadMatch = pathname.match(/^\/share\/([a-z0-9]+)(\/raw)?$/);
  if (method === 'GET' && downloadMatch) {
    const [, id, raw] = downloadMatch;
    const item = shareItems.get(id);
    if (!item) {
      response.writeHead(404, { 'content-type': 'text/plain' });
      response.end('gone');
      return;
    }
    if (item.kind === 'text') {
      response.writeHead(200, {
        'content-type': 'text/plain; charset=utf-8',
        'cache-control': 'no-store',
      });
      response.end(item.text);
      return;
    }
    if (raw) {
      response.writeHead(200, { 'content-type': 'text/plain; charset=utf-8' });
      response.end(item.text);
      return;
    }
    const stat = fs.statSync(item.file);
    response.writeHead(200, {
      'content-type': 'application/octet-stream',
      'x-content-type-options': 'nosniff',
      'content-length': stat.size,
      'content-disposition': `attachment; filename*=UTF-8''${encodeURIComponent(item.name).replace(/['()*]/g, (ch) => `%${ch.charCodeAt(0).toString(16)}`)}`,
      'cache-control': 'no-store',
    });
    fs.createReadStream(item.file).pipe(response);
    return;
  }

  // Upload text.
  if (method === 'POST' && pathname === '/share/text') {
    let body = '';
    request.setEncoding('utf8');
    request.on('data', (chunk) => {
      body += chunk;
      if (body.length > SHARE_MAX_TEXT) {
        replyJson(413, { ok: false, message: 'Text too large (1 MB max).' });
        request.destroy();
      }
    });
    request.on('end', () => {
      if (!request.readableEnded && request.destroyed) return;
      let parsed;
      try { parsed = JSON.parse(body || '{}'); } catch { replyJson(400, { ok: false, message: 'Invalid JSON.' }); return; }
      const text = typeof parsed?.text === 'string' ? parsed.text : '';
      if (!text) { replyJson(400, { ok: false, message: 'Empty.' }); return; }
      const id = `t${++shareSeq}${Date.now().toString(36)}`;
      shareItems.set(id, {
        kind: 'text', name: String(parsed.name || 'text').slice(0, 200), text,
        size: Buffer.byteLength(text), mime: 'text/plain', at: Date.now(),
      });
      shareSweep();
      replyJson(200, { ok: true, id });
    });
    return;
  }

  // Upload a file (multipart not needed: the client sends raw bytes + query).
  if (method === 'POST' && pathname === '/share/file') {
    shareSweep();
    if (shareTotalBytes() > SHARE_MAX_TOTAL) {
      replyJson(507, { ok: false, message: 'Share storage full (1 GB). Remove old items.' });
      return;
    }
    const name = path.basename(url.searchParams.get('name') || 'file.bin');
    const id = `f${++shareSeq}${Date.now().toString(36)}`;
    const dest = path.join(shareDir, id);
    const out = fs.createWriteStream(dest);
    let size = 0;
    let aborted = false;
    request.on('data', (chunk) => {
      size += chunk.length;
      if (size > SHARE_MAX_FILE) {
        aborted = true;
        replyJson(413, { ok: false, message: 'File too large (500 MB max).' });
        out.destroy();
        fs.rm(dest, { force: true }, () => {});
        request.destroy();
      } else if (!out.destroyed && !out.write(chunk)) {
        request.pause();
        out.once('drain', () => request.resume());
      }
    });
    request.on('end', () => {
      if (aborted) return;
      out.end(() => {
        shareItems.set(id, {
          kind: 'file', name, file: dest, size,
          mime: url.searchParams.get('mime') || 'application/octet-stream',
          at: Date.now(),
        });
        replyJson(200, { ok: true, id, size });
      });
    });
    request.on('error', () => {
      out.destroy();
      fs.rm(dest, { force: true }, () => {});
    });
    return;
  }

  // Remove one item (frees storage without waiting for the TTL).
  if (method === 'DELETE' && pathname.startsWith('/share/')) {
    const id = pathname.slice('/share/'.length).split('/')[0];
    const item = shareItems.get(id);
    if (item?.file) fs.rm(item.file, { force: true }, () => {});
    shareItems.delete(id);
    replyJson(200, { ok: true });
    return;
  }

  response.writeHead(405, { 'content-type': 'text/plain' });
  response.end('method not allowed');
}

function onUpgrade(request, socket, head) {
  const origin = request.headers.origin || '';
  if (!isLoopback(request) || !allowedOrigin(origin)) {
    socket.write('HTTP/1.1 403 Forbidden\r\n\r\n');
    socket.destroy();
    return;
  }
  const pathname = (request.url || '/').split('?')[0];
  const key = request.headers['sec-websocket-key'];
  const acceptKey = crypto.createHash('sha1').update(`${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest('base64');
  socket.write(
    'HTTP/1.1 101 Switching Protocols\r\n' +
    'Upgrade: websocket\r\n' +
    'Connection: Upgrade\r\n' +
    `Sec-WebSocket-Accept: ${acceptKey}\r\n` +
    `Access-Control-Allow-Origin: ${origin}\r\n` +
    'Access-Control-Allow-Private-Network: true\r\n' +
    '\r\n',
  );
  // Second-screen input has its own protocol: JSON commands straight to the
  // macOS event injector, no ADB relay handshake. It builds its own frame
  // reader, so return before creating one here.
  if (pathname === '/screen-input') {
    startScreenInput(request, socket, head);
    return;
  }
  const readExact = frameReader(socket, head);
  (async () => {
    try {
      const first = await readFrame(readExact);
      const requestBody = JSON.parse(first.payload.toString('utf8'));
      const host = String(requestBody.host || '');
      const remotePort = Number(requestBody.port);
      if (!isLanAddress(host) || !Number.isInteger(remotePort) || remotePort < 1 || remotePort > 65535) {
        sendFrame(socket, 0x1, JSON.stringify({ type: 'error', message: 'Use the phone\'s local IP address, e.g. 192.168.1.10.' }));
        socket.end();
        return;
      }
      const tcp = net.connect({ host, port: remotePort });
      tcp.setNoDelay(true);
      let dialed = false;
      const failDial = (err) => {
        if (dialed) return;
        dialed = true;
        clearTimeout(timer);
        const message = err?.message === 'timed out'
          ? `Unable to reach ${host}:${remotePort}. timed out`
          : `Unable to reach ${host}:${remotePort}. ${err?.message || 'failed'}`;
        try { sendFrame(socket, 0x1, JSON.stringify({ type: 'error', message })); } catch {}
        socket.end();
        tcp.destroy();
      };
      const timer = setTimeout(() => failDial(new Error('timed out')), 5000);
      tcp.once('error', failDial);
      tcp.once('connect', () => {
        if (dialed) {
          tcp.destroy();
          return;
        }
        dialed = true;
        clearTimeout(timer);
        tcp.off('error', failDial);
        sendFrame(socket, 0x1, JSON.stringify({ type: 'ok' }));

        accept(socket, tcp, readExact);
      });
    } catch {
      socket.destroy();
    }
  })();
}

const server = http.createServer(onRequest);
server.on('upgrade', onUpgrade);
const httpHost = lanShare ? '0.0.0.0' : '127.0.0.1';
server.listen(port, httpHost, () => {
  console.log(`Wi-Fi bridge listening on http://${httpHost}:${port}`);
});

function loadOrGenerateCerts() {
  const certFile = path.join(certDir, 'cert.pem');
  const keyFile = path.join(certDir, 'key.pem');
  if (fs.existsSync(certFile) && fs.existsSync(keyFile)) {
    return { cert: fs.readFileSync(certFile), key: fs.readFileSync(keyFile) };
  }
  try {
    fs.mkdirSync(certDir, { recursive: true });
    execSync(`openssl req -x509 -newkey rsa:2048 -keyout "${keyFile}" -out "${certFile}" -days 365 -nodes -subj "/CN=127.0.0.1" -addext "subjectAltName=IP:127.0.0.1,DNS:localhost"`, { stdio: 'ignore' });
    if (fs.existsSync(certFile) && fs.existsSync(keyFile)) {
      console.log('Local SSL certificate (WSS) successfully generated.');
      return { cert: fs.readFileSync(certFile), key: fs.readFileSync(keyFile) };
    }
  } catch (err) {
    console.warn('Failed to automatically generate SSL certificate:', err?.message || err);
  }
  return null;
}

const certs = loadOrGenerateCerts();
if (certs) {
  const secure = https.createServer(certs, onRequest);
  secure.on('upgrade', onUpgrade);
  secure.listen(securePort, '127.0.0.1', () => {
    console.log(`Wi-Fi bridge listening on https://127.0.0.1:${securePort}`);
  });
} else {
  console.log('No wifi-bridge-certs found, wss://127.0.0.1 is disabled (only ws://127.0.0.1:8765 is active).');
}
BRIDGE_EOF

cat << 'APP_PAGE_EOF' > "$INSTALL_DIR/index.html"
<!DOCTYPE html>
<html lang="en" class="dark h-full">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>WebScrcpy — Mirror & Control Android from Your Browser</title>
  <link rel="icon" type="image/svg+xml" href="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 32 32'%3E%3Crect x='1' y='1' width='30' height='30' rx='8' fill='%23111827'/%3E%3Cpath d='M17 9H8a2 2 0 0 0-2 2v8a2 2 0 0 0 2 2h9m-5 0v4m-3 0h7' fill='none' stroke='%2367e8f9' stroke-width='2.5' stroke-linecap='round' stroke-linejoin='round'/%3E%3Crect x='19' y='7' width='8' height='19' rx='2.5' fill='%236ee7b7'/%3E%3Cpath d='M22 22.5h2' stroke='%23111827' stroke-width='1.5' stroke-linecap='round'/%3E%3C/svg%3E">
  <meta name="description" content="Mirror and control your Android phone from a web browser over USB or Wi-Fi. No app install needed.">
  <meta property="og:title" content="WebScrcpy — Android Mirroring in Your Browser">
  <meta property="og:description" content="Mirror and control your Android phone from a web browser over USB or Wi-Fi. No app install needed.">
  <meta property="og:type" content="website">
  <meta property="og:url" content="https://webscrcpy.vercel.app/">
  <meta property="og:image" content="https://webscrcpy.vercel.app/icon-512.png">
  <meta name="twitter:card" content="summary_large_image">
  <meta name="twitter:title" content="WebScrcpy — Android Mirroring in Your Browser">
  <meta name="twitter:description" content="Mirror and control your Android phone from a web browser over USB or Wi-Fi.">
  <meta name="theme-color" content="#09090b">

  <script src="https://cdn.tailwindcss.com"></script>
  <link rel="stylesheet" href="https://cdnjs.cloudflare.com/ajax/libs/font-awesome/6.5.1/css/all.min.css">
  <link href="https://fonts.googleapis.com/css2?family=Inter:wght@400;500;600&family=JetBrains+Mono:wght@400;500&display=swap" rel="stylesheet">
  <script src="https://cdnjs.cloudflare.com/ajax/libs/qrcodejs/1.0.0/qrcode.min.js"></script>
  <script src="https://unpkg.com/peerjs@1.5.4/dist/peerjs.min.js"></script>

  <script>
    tailwind.config = {
      darkMode: 'class',
      theme: {
        extend: {
          fontFamily: {
            sans: ['Inter', 'sans-serif'],
            mono: ['JetBrains Mono', 'monospace']
          }
        }
      }
    }
  </script>

  <style>
    body { background-color: #09090b; color: #f4f4f5; font-family: 'Inter', sans-serif; }
    .hidden { display: none !important; }
    .term-scroll::-webkit-scrollbar { width: 4px; }
    .term-scroll::-webkit-scrollbar-thumb { background: #27272a; border-radius: 4px; }
    canvas { touch-action: none; user-select: none; }
    body.is-fullscreen {
      background-color: #000000 !important;
    }
    body.is-fullscreen header {
      opacity: 0 !important;
      pointer-events: none !important;
      transition: opacity .15s ease;
    }    body.is-fullscreen header:hover,
    body.is-fullscreen.using-keyboard header:focus-within,
    body.is-fullscreen.tools-visible header {
      opacity: 1 !important;
      pointer-events: auto !important;
    }
    body.is-fullscreen #screenTools,
    body.mirroring #screenTools {
      opacity: 0 !important;
      pointer-events: none !important;
      transition: opacity .15s ease;
    }
    body.is-fullscreen #screenTools:hover,
    body.is-fullscreen.tools-visible #screenTools,
    body.mirroring.tools-visible #screenTools {
      opacity: 0.9 !important;
      pointer-events: auto !important;
    }
    body.is-fullscreen main {
      padding: 0 !important;
      margin: 0 !important;
      height: 100vh !important;
      max-height: 100vh !important;
      width: 100vw !important;
      max-width: 100vw !important;
      overflow: hidden !important;
      display: flex !important;
      align-items: center !important;
      justify-content: center !important;
    }
    body.is-fullscreen #videoCanvas {
      max-height: 100vh !important;
      height: 100vh !important;
      max-width: 100vw !important;
      width: auto !important;
      border-radius: 0 !important;
      box-shadow: none !important;
      border: none !important;
      outline: none !important;
      margin: 0 !important;
      padding: 0 !important;
    }
    body.is-fullscreen #dropOverlay {
      inset: 0 !important;
      border-radius: 0 !important;
    }
    input[type=range] { accent-color: #e4e4e7; }
    /* Mobile: keep side tools reachable and smaller */
    @media (max-width: 640px) {
      #screenTools { left: 0.25rem; padding: 0.25rem; gap: 0.125rem; }
      #screenTools button { width: 1.75rem; height: 1.75rem; }
      #downloadPanel, #changelogPanel, #devicePanel, #settingsPanel, #secondScreenPanel, #sharePanel {
        left: 0.5rem; right: 0.5rem; width: auto; max-width: none;
      }
    }
    .popout { transition: opacity .15s cubic-bezier(0.16, 1, 0.3, 1), transform .15s cubic-bezier(0.16, 1, 0.3, 1); }
    .popout.closed { opacity: 0; transform: translateY(-6px) scale(.98); pointer-events: none; }
  </style>
</head>
<body class="h-full overflow-hidden selection:bg-zinc-800 selection:text-zinc-100">

  <!-- ERROR BANNER -->
  <div id="errorBanner" class="hidden fixed top-16 left-1/2 -translate-x-1/2 z-50 max-w-[92vw] sm:max-w-md px-3.5 py-2 rounded-xl bg-red-950/90 backdrop-blur-xl border border-red-800/80 shadow-2xl shadow-black/50 flex items-start gap-2">
    <i class="fa-solid fa-triangle-exclamation text-red-400 text-xs mt-0.5"></i>
    <span id="errorBannerText" class="text-[11px] text-red-100 leading-snug flex-1"></span>
    <button id="btnErrorClose" type="button" class="text-red-400/70 hover:text-red-200 text-[10px] shrink-0"><i class="fa-solid fa-xmark"></i></button>
  </div>

  <!-- TOP BAR -->
  <header class="fixed top-0 inset-x-0 z-30 flex items-center justify-between gap-2 px-3 sm:px-5 py-2 sm:py-2.5 bg-zinc-950/80 backdrop-blur-md border-b border-zinc-800/60">
    <div class="flex items-center gap-2 sm:gap-3 min-w-0">
      <div class="flex items-center gap-2 sm:gap-2.5 min-w-0">
        <span id="statusDot" class="w-2 h-2 rounded-full bg-zinc-600 shrink-0"></span>
        <span id="txtDeviceName" class="text-xs font-medium text-zinc-400 truncate max-w-[110px] sm:max-w-[200px] md:max-w-none">No device connected</span>
      </div>
      <div id="viewModeSwitch" class="flex items-center p-0.5 rounded-full bg-zinc-900 border border-zinc-800 text-xs shrink-0">
        <button type="button" id="btnModeMirror" class="px-2 sm:px-3 py-1 rounded-full bg-zinc-800 text-zinc-100 font-medium transition flex items-center gap-1.5">
          <i class="fa-solid fa-mobile-screen text-[10px]"></i><span class="hidden xs:inline sm:inline">Mirror</span>
        </button>
        <button type="button" id="btnModeRemote" class="px-2 sm:px-3 py-1 rounded-full text-zinc-400 hover:text-zinc-100 transition flex items-center gap-1.5">
          <i class="fa-solid fa-qrcode text-[10px]"></i><span class="hidden sm:inline">Remote</span>
        </button>
      </div>
    </div>

    <div class="flex items-center gap-1.5 sm:gap-2">
      <div class="hidden sm:flex items-center gap-2 text-[11px] font-mono text-zinc-500 mr-1">
        <span id="badgeRes">--</span>
        <span class="text-zinc-700">·</span>
        <span id="badgeFps">0 FPS</span>
      </div>
      <button id="btnFullscreen" title="Fullscreen" class="w-8 h-8 rounded-full border border-zinc-800/60 bg-zinc-900/50 text-zinc-400 hover:text-zinc-100 hover:bg-zinc-800 transition flex items-center justify-center">
        <i class="fa-solid fa-expand text-xs"></i>
      </button>
      <button id="btnPip" title="Picture in Picture (Ctrl+A minimizes)" class="w-8 h-8 rounded-full border border-zinc-800/60 bg-zinc-900/50 text-zinc-400 hover:text-zinc-100 hover:bg-zinc-800 transition flex items-center justify-center">
        <i class="fa-solid fa-clone text-xs"></i>
      </button>
      <button id="btnDownloadHelper" title="Wi-Fi Bridge Helper" class="w-8 h-8 rounded-full border border-zinc-800/60 bg-zinc-900/50 text-zinc-400 hover:text-zinc-100 hover:bg-zinc-800 transition flex items-center justify-center">
        <i class="fa-solid fa-wifi text-xs"></i>
      </button>
      <button id="btnSecondScreen" title="Second Screen (USB)" hidden class="w-8 h-8 rounded-full border border-zinc-800/60 bg-zinc-900/50 text-zinc-400 hover:text-zinc-100 hover:bg-zinc-800 transition items-center justify-center">
        <i class="fa-solid fa-display text-xs"></i>
      </button>
      <button id="btnShare" title="Share — text, files, folders between your devices" hidden class="w-8 h-8 rounded-full border border-zinc-800/60 bg-zinc-900/50 text-zinc-400 hover:text-zinc-100 hover:bg-zinc-800 transition items-center justify-center relative">
        <i class="fa-solid fa-right-left text-xs"></i>
        <span id="shareBadge" class="hidden absolute top-1.5 right-1.5 w-1.5 h-1.5 rounded-full bg-emerald-400 ring-2 ring-zinc-950"></span>
      </button>
      <button id="btnSettings" title="Settings" class="w-8 h-8 rounded-full border border-zinc-800/60 bg-zinc-900/50 text-zinc-400 hover:text-zinc-100 hover:bg-zinc-800 transition flex items-center justify-center">
        <i class="fa-solid fa-sliders text-xs"></i>
      </button>
      <button id="btnChangelog" title="Changelog" class="relative w-8 h-8 rounded-full border border-zinc-800/60 bg-zinc-900/50 text-zinc-400 hover:text-zinc-100 hover:bg-zinc-800 transition flex items-center justify-center">
        <i class="fa-solid fa-bell text-xs"></i>
        <span id="changelogBadge" class="absolute top-1.5 right-1.5 w-1.5 h-1.5 rounded-full bg-zinc-300 ring-2 ring-zinc-950"></span>
      </button>
      <button id="btnWebUsbConnect" class="h-8 px-2.5 sm:px-3.5 rounded-full bg-zinc-100 text-zinc-900 hover:bg-white text-xs font-medium transition flex items-center gap-1.5 ml-0.5 sm:ml-1 shadow-sm">
        <i class="fa-brands fa-usb text-[11px]"></i><span class="hidden sm:inline">Connect</span>
      </button>
    </div>
  </header>

  <!-- SCREEN -->
  <main class="relative h-full flex items-center justify-center px-2 sm:px-6 pt-16 pb-2 sm:pb-6">
    <div id="dropOverlay" class="hidden absolute inset-4 z-50 flex flex-col items-center justify-center bg-zinc-950/85 backdrop-blur-md border border-dashed border-zinc-700/80 rounded-3xl pointer-events-none transition-all">
      <div class="w-12 h-12 rounded-2xl bg-zinc-900 border border-zinc-800 flex items-center justify-center text-zinc-300 mb-2.5 shadow-lg">
        <svg width="22" height="22" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round">
          <rect x="5" y="2" width="14" height="20" rx="3"/>
          <path d="M12 6v8m0 0l-3-3m3 3l3-3"/>
          <path d="M10 18h4"/>
        </svg>
      </div>
      <p class="text-xs font-medium text-zinc-200">Drop file to transfer to phone</p>
      <p class="text-[11px] text-zinc-500 font-mono mt-0.5">/sdcard/Download/</p>
    </div>

    <div id="pipView" class="hidden absolute inset-0 flex flex-col items-center justify-center text-center gap-3 select-none">
      <i class="fa-solid fa-clone text-2xl text-zinc-600"></i>
      <p class="text-xs font-medium text-zinc-400">Playing in Picture-in-Picture</p>
      <p class="text-[11px] text-zinc-600">Press Ctrl+A to minimize or restore.</p>
      <button id="btnExitPip" class="h-8 px-4 rounded-full border border-zinc-800 bg-zinc-900/60 text-zinc-300 hover:bg-zinc-800 hover:text-white text-xs font-medium transition">Back to this tab</button>
    </div>

    <div id="modeChooser" class="hidden flex flex-col items-center justify-center text-center gap-3.5 select-none px-6">
      <div class="w-14 h-14 rounded-2xl bg-zinc-900 border border-zinc-800 flex items-center justify-center text-zinc-400 text-2xl shadow-lg">
        <i class="fa-solid fa-display"></i>
      </div>
      <div class="space-y-1">
        <p class="text-xs font-medium text-zinc-200">Samsung DeX is available</p>
        <p id="modeChooserHint" class="text-[11px] text-zinc-500 max-w-sm leading-relaxed">Choose between phone screen mirroring or the DeX desktop.</p>
      </div>
      <div class="flex items-center gap-2 pt-1">
        <button id="btnChooseMirror" class="h-8 px-4 rounded-full bg-zinc-100 text-zinc-900 hover:bg-white text-xs font-medium transition shadow-sm">Mirror</button>
        <button id="btnChooseDex" class="h-8 px-4 rounded-full border border-zinc-800 bg-zinc-900 text-zinc-300 hover:bg-zinc-800 hover:text-white text-xs font-medium transition">DeX</button>
      </div>
    </div>

    <div id="idleView" class="flex flex-col items-center text-center gap-3.5 select-none px-6 py-12 max-w-md">
      <div class="w-14 h-14 rounded-2xl bg-zinc-900 border border-zinc-800/80 flex items-center justify-center text-zinc-400 text-xl shadow-lg">
        <i class="fa-solid fa-mobile-screen"></i>
      </div>
      <div class="space-y-1">
        <h2 class="text-xs font-semibold text-zinc-200">No device connected</h2>
        <p class="text-[11px] text-zinc-500 leading-relaxed">
          Connect your Android device via USB cable or setup Wi-Fi for wireless mirroring.
        </p>
      </div>
      <div class="flex items-center gap-2 pt-1">
        <button id="btnIdleConnect" type="button" class="h-8 px-4 rounded-full bg-zinc-100 hover:bg-white text-zinc-900 text-xs font-medium transition flex items-center gap-2 shadow-sm">
          <i class="fa-brands fa-usb text-[11px]"></i> Connect USB
        </button>
        <button id="btnIdleWifiHelper" type="button" class="h-8 px-4 rounded-full border border-zinc-800 bg-zinc-900 text-zinc-300 hover:bg-zinc-800 hover:text-white text-xs font-medium transition flex items-center gap-2">
          <i class="fa-solid fa-wifi text-[11px]"></i> Wi-Fi Setup
        </button>
      </div>
    </div>

    <canvas id="videoCanvas" tabindex="0" class="hidden cursor-pointer touch-none outline-none rounded-2xl shadow-2xl shadow-black" style="max-height: calc(100vh - 6.5rem); max-width: 100%; width: auto; height: auto;"></canvas>

    <!-- WIRELESS PHONE REMOTE VIEW -->
    <div id="remoteView" class="hidden w-full max-w-sm max-h-[calc(100vh-5.5rem)] flex flex-col justify-start py-2 select-none overflow-y-auto term-scroll px-1 z-20">
      <div id="remoteCard" class="rounded-2xl bg-zinc-900/95 backdrop-blur-xl border border-zinc-800/80 p-5 shadow-2xl space-y-4">
        <!-- Top status header -->
        <div class="flex items-center justify-between pb-3 border-b border-zinc-800/80">
          <div class="flex items-center gap-2.5 min-w-0">
            <span id="remoteStatusDot" class="w-2 h-2 rounded-full bg-zinc-600 shrink-0"></span>
            <div class="min-w-0">
              <span class="block text-xs font-medium text-zinc-200">Phone Remote</span>
              <span id="remoteStatusText" class="block text-[10px] text-zinc-500 truncate">WebRTC P2P</span>
            </div>
          </div>
        </div>

        <!-- Center QR Code & Pairing -->
        <div class="flex flex-col items-center justify-center py-1 space-y-3">
          <div class="p-3 bg-white rounded-xl shadow-lg flex items-center justify-center relative min-w-[190px] min-h-[190px]">
            <div id="remoteQrBox"></div>
            <div id="remoteQrSpinner" class="absolute inset-0 flex items-center justify-center bg-white rounded-xl">
              <i class="fa-solid fa-spinner fa-spin text-zinc-600 text-xl"></i>
            </div>
          </div>

          <!-- Peer Status Indicator -->
          <div id="remotePeerStatusCard" class="flex items-center justify-center gap-2 px-3 py-1 rounded-full bg-zinc-950 border border-zinc-800 text-xs font-mono">
            <span id="remotePeerDot" class="w-1.5 h-1.5 rounded-full bg-zinc-400 animate-pulse"></span>
            <span id="remotePeerText" class="text-zinc-400 text-[11px]">Generating pairing link...</span>
          </div>

          <!-- Activity indicator when commands are received -->
          <div id="remoteActivityPill" class="hidden text-[11px] font-mono text-zinc-300 flex items-center gap-1.5 transition">
            <i class="fa-solid fa-check text-[10px]"></i>
            <span id="remoteActivityText">Command received</span>
          </div>
        </div>

        <!-- Direct Pairing Link -->
        <div class="pt-2 border-t border-zinc-800/80 space-y-2">
          <div class="flex items-center justify-between text-[11px] text-zinc-400 px-0.5">
            <span>Direct Pairing Link</span>
            <a id="btnOpenRemoteTab" href="#" target="_blank" rel="noopener noreferrer" class="text-zinc-400 hover:text-zinc-200 transition flex items-center gap-1 cursor-pointer">
              <span>Open Tab</span>
              <i class="fa-solid fa-arrow-up-right-from-square text-[9px]"></i>
            </a>
          </div>
          <div class="flex items-center gap-2">
            <input type="text" id="remotePeerUrlInput" readonly class="flex-1 min-w-0 bg-zinc-950 border border-zinc-800 rounded-lg px-2.5 py-1.5 text-[11px] font-mono text-zinc-300 select-all focus:outline-none" placeholder="Waiting for Peer ID...">
            <button id="btnCopyRemoteUrl" type="button" class="h-7 px-3 rounded-lg bg-zinc-800 hover:bg-zinc-700 text-zinc-200 text-xs font-medium transition flex items-center gap-1.5 shrink-0">
              <i class="fa-solid fa-copy text-[10px]"></i> <span id="txtCopyRemoteUrl">Copy</span>
            </button>
          </div>
        </div>

        <!-- Local / file:// warning and host IP helper -->
        <div id="remoteLocalWarning" class="hidden p-3 rounded-xl bg-zinc-950 border border-zinc-800 text-[11px] space-y-2">
          <div class="flex items-center justify-between">
            <div class="flex items-center gap-1.5 font-medium text-zinc-300">
              <i class="fa-solid fa-network-wired text-xs"></i>
              <span>LAN Network Setup</span>
            </div>
            <span id="remoteAutoIpBadge" class="text-[9px] font-mono px-1.5 py-0.5 rounded bg-zinc-900 border border-zinc-800 text-zinc-400">Probing IP...</span>
          </div>
          <p id="remoteLocalWarningDesc" class="text-zinc-400 text-[10px] leading-relaxed">
            Phones cannot access localhost. Auto-detecting your computer's LAN IP for the QR code:
          </p>
          <div class="flex items-center gap-1.5">
            <input type="text" id="inputCustomHost" placeholder="e.g. 192.168.1.10:8000" class="flex-1 min-w-0 bg-zinc-900 border border-zinc-800 rounded-lg px-2 py-1 text-[11px] font-mono text-zinc-200 placeholder:text-zinc-600 focus:outline-none focus:border-zinc-700">
            <button type="button" id="btnAutoDetectIp" title="Auto-detect local IP" class="h-6 px-2 rounded-lg bg-zinc-800 hover:bg-zinc-700 text-zinc-200 text-[10px] font-medium transition flex items-center gap-1 shrink-0">
              <i class="fa-solid fa-wand-magic-sparkles text-[9px]"></i> <span>Auto</span>
            </button>
            <button type="button" id="btnApplyCustomHost" class="h-6 px-2.5 rounded-lg bg-zinc-800 hover:bg-zinc-700 text-zinc-200 text-[10px] font-medium transition flex items-center gap-1 shrink-0">
              <i class="fa-solid fa-rotate text-[9px]"></i> <span>Update</span>
            </button>
          </div>
        </div>

        <!-- Quick instructions -->
        <div class="rounded-xl bg-zinc-950/60 border border-zinc-800/60 p-3 space-y-1.5 text-[11px]">
          <span class="font-medium text-zinc-300 block text-xs">Instructions</span>
          <ul class="text-zinc-400 space-y-1 leading-relaxed list-disc list-inside text-[10px]">
            <li>Scan QR with your phone camera.</li>
            <li>Connects directly via WebRTC peer-to-peer (zero video bandwidth).</li>
            <li>Control TV, media playback, volume, and text input from your phone.</li>
          </ul>
        </div>
      </div>
    </div>
  </main>

  <!-- SCREEN FLOATING DOCK -->
  <div id="screenTools" class="hidden fixed left-4 top-1/2 -translate-y-1/2 z-20 flex flex-col p-1.5 rounded-2xl bg-zinc-900/80 backdrop-blur-xl border border-zinc-800/80 shadow-2xl shadow-black/50 gap-1">
    <button id="btnToolRemote" type="button" title="Toggle Remote" class="w-8 h-8 rounded-xl text-zinc-400 hover:text-white hover:bg-zinc-800 transition flex items-center justify-center text-xs">
      <i class="fa-solid fa-qrcode"></i>
    </button>
    <button id="btnFit" type="button" title="Fit to screen" class="w-8 h-8 rounded-xl text-zinc-400 hover:text-white hover:bg-zinc-800 transition flex items-center justify-center text-xs">
      <i class="fa-solid fa-up-right-and-down-left-from-center"></i>
    </button>
    <button id="btnScreenshot" type="button" title="Take screenshot" class="w-8 h-8 rounded-xl text-zinc-400 hover:text-white hover:bg-zinc-800 transition flex items-center justify-center text-xs">
      <i class="fa-solid fa-camera"></i>
    </button>
    <div class="w-full h-px bg-zinc-800/80 my-0.5"></div>
    <button id="btnZoomIn" type="button" title="Zoom in" class="w-8 h-8 rounded-xl text-zinc-400 hover:text-white hover:bg-zinc-800 transition flex items-center justify-center text-xs">
      <i class="fa-solid fa-magnifying-glass-plus"></i>
    </button>
    <button id="btnZoomOut" type="button" title="Zoom out" class="w-8 h-8 rounded-xl text-zinc-400 hover:text-white hover:bg-zinc-800 transition flex items-center justify-center text-xs">
      <i class="fa-solid fa-magnifying-glass-minus"></i>
    </button>
    <div class="w-full h-px bg-zinc-800/80 my-0.5"></div>
    <button id="btnVolUp" type="button" title="Volume up" class="w-8 h-8 rounded-xl text-zinc-400 hover:text-white hover:bg-zinc-800 transition flex items-center justify-center text-xs">
      <i class="fa-solid fa-plus"></i>
    </button>
    <button id="btnVolDown" type="button" title="Volume down" class="w-8 h-8 rounded-xl text-zinc-400 hover:text-white hover:bg-zinc-800 transition flex items-center justify-center text-xs">
      <i class="fa-solid fa-minus"></i>
    </button>
    <div class="w-full h-px bg-zinc-800/80 my-0.5"></div>
    <button id="btnSyncClipboard" type="button" title="Sync clipboard to phone" class="w-8 h-8 rounded-xl text-zinc-400 hover:text-white hover:bg-zinc-800 transition flex items-center justify-center text-xs">
      <i class="fa-solid fa-clipboard"></i>
    </button>
  </div>

  <!-- POPOUT WI-FI DOWNLOAD HELPER GUIDELINE -->
  <div id="downloadPanel" class="popout closed fixed top-14 right-4 z-40 w-[380px] max-w-[calc(100vw-2rem)] rounded-2xl bg-zinc-900/95 backdrop-blur-xl border border-zinc-800/80 shadow-2xl p-4 space-y-3.5">
    <div class="flex items-center justify-between px-1">
      <div class="flex items-center gap-2">
        <i class="fa-solid fa-wifi text-xs text-zinc-400"></i>
        <span class="text-xs font-semibold text-zinc-200">Wi-Fi Bridge Helper</span>
      </div>
      <button id="btnCloseDownload" class="w-6 h-6 rounded-full text-zinc-400 hover:text-white hover:bg-zinc-800 transition flex items-center justify-center">
        <i class="fa-solid fa-xmark text-xs"></i>
      </button>
    </div>

    <!-- Platform tabs -->
    <div class="flex items-center p-0.5 rounded-full bg-zinc-950 border border-zinc-800 text-xs" role="tablist">
      <button type="button" id="tabMac" role="tab" aria-selected="true" class="flex-1 px-3 py-1.5 rounded-full bg-zinc-800 text-zinc-100 font-medium transition flex items-center justify-center gap-1.5">
        <i class="fa-brands fa-apple text-[10px]"></i> macOS
      </button>
      <button type="button" id="tabWin" role="tab" aria-selected="false" class="flex-1 px-3 py-1.5 rounded-full text-zinc-400 hover:text-zinc-100 transition flex items-center justify-center gap-1.5">
        <i class="fa-brands fa-windows text-[10px]"></i> Windows
      </button>
    </div>

    <!-- ============ macOS pane ============ -->
    <div id="paneMac" class="space-y-3.5">
      <!-- Step 1 -->
      <div class="rounded-xl bg-zinc-950 border border-zinc-800/80 p-3 space-y-2">
        <div class="flex items-center justify-between">
          <span class="text-xs font-medium text-zinc-300 flex items-center gap-1.5">
            <span class="w-4 h-4 rounded-full bg-zinc-800 text-zinc-400 text-[9px] font-semibold flex items-center justify-center shrink-0">1</span>
            Connect phone over Wi-Fi
          </span>
          <button id="btnCopyConnectCmd" type="button" class="text-[10px] text-zinc-300 hover:text-white px-2 py-0.5 rounded-md bg-zinc-900 border border-zinc-700 hover:border-zinc-500 transition flex items-center gap-1 shrink-0">
            <i class="fa-solid fa-copy text-[9px]"></i> <span id="txtCopyConnectCmd">Copy</span>
          </button>
        </div>
        <div class="font-mono text-[10px] text-zinc-300 bg-zinc-900/60 p-2 rounded-lg border border-zinc-800 break-all select-all">
          <code id="connectCmd">curl -fsSL https://webscrcpy.vercel.app/connect-wifi.sh | bash</code>
        </div>
        <p class="text-[10px] text-zinc-500 leading-normal">
          Paste in Terminal. Finds your phone over Wi-Fi, or walks you through the one-time USB handoff.
        </p>
      </div>

      <!-- Step 2 -->
      <div class="rounded-xl bg-zinc-950 border border-zinc-800/80 p-3 space-y-2">
        <div class="flex items-center justify-between">
          <span class="text-xs font-medium text-zinc-300 flex items-center gap-1.5">
            <span class="w-4 h-4 rounded-full bg-zinc-800 text-zinc-400 text-[9px] font-semibold flex items-center justify-center shrink-0">2</span>
            Keep the helper running
          </span>
          <button id="btnCopyMacCmd" type="button" class="text-[10px] text-zinc-300 hover:text-white px-2 py-0.5 rounded-md bg-zinc-900 border border-zinc-700 hover:border-zinc-500 transition flex items-center gap-1 shrink-0">
            <i class="fa-solid fa-copy text-[9px]"></i> <span id="txtCopyMacCmd">Copy</span>
          </button>
        </div>
        <div class="font-mono text-[10px] text-zinc-300 bg-zinc-900/60 p-2 rounded-lg border border-zinc-800 break-all select-all">
          <code id="macInstallCmd">curl -fsSL https://webscrcpy.vercel.app/install-mac.sh | bash</code>
        </div>
        <p class="text-[10px] text-zinc-500 leading-normal">
          Installs the helper as a background service so phones appear under Nearby and it survives reboots.
        </p>
      </div>
    </div>

    <!-- ============ Windows pane ============ -->
    <div id="paneWin" class="hidden space-y-3.5">
      <!-- Step 1 -->
      <div class="rounded-xl bg-zinc-950 border border-zinc-800/80 p-3 space-y-2">
        <div class="flex items-center justify-between">
          <span class="text-xs font-medium text-zinc-300 flex items-center gap-1.5">
            <span class="w-4 h-4 rounded-full bg-zinc-800 text-zinc-400 text-[9px] font-semibold flex items-center justify-center shrink-0">1</span>
            Connect phone over Wi-Fi
          </span>
          <button id="btnCopyWinConnectCmd" type="button" class="text-[10px] text-zinc-300 hover:text-white px-2 py-0.5 rounded-md bg-zinc-900 border border-zinc-700 hover:border-zinc-500 transition flex items-center gap-1 shrink-0">
            <i class="fa-solid fa-copy text-[9px]"></i> <span id="txtCopyWinConnectCmd">Copy</span>
          </button>
        </div>
        <div class="font-mono text-[10px] text-zinc-300 bg-zinc-900/60 p-2 rounded-lg border border-zinc-800 break-all select-all">
          <code id="winConnectCmd">powershell -ExecutionPolicy Bypass -c "irm https://webscrcpy.vercel.app/connect-wifi.ps1 | iex"</code>
        </div>
        <p class="text-[10px] text-zinc-500 leading-normal">
          Paste in PowerShell. Finds your phone over Wi-Fi, or walks you through the one-time USB handoff.
        </p>
        <p class="text-[10px] text-zinc-600 leading-normal flex items-start gap-1">
          <i class="fa-solid fa-circle-info text-[9px] mt-0.5 shrink-0"></i>
          <span>Needs adb: <code class="font-mono text-zinc-500">winget install Google.PlatformTools</code></span>
        </p>
      </div>

      <!-- Step 2 -->
      <div class="rounded-xl bg-zinc-950 border border-zinc-800/80 p-3 space-y-2">
        <div class="flex items-center justify-between">
          <span class="text-xs font-medium text-zinc-300 flex items-center gap-1.5">
            <span class="w-4 h-4 rounded-full bg-zinc-800 text-zinc-400 text-[9px] font-semibold flex items-center justify-center shrink-0">2</span>
            Keep the helper running
          </span>
          <button id="btnCopyWinCmd" type="button" class="text-[10px] text-zinc-300 hover:text-white px-2 py-0.5 rounded-md bg-zinc-900 border border-zinc-700 hover:border-zinc-500 transition flex items-center gap-1 shrink-0">
            <i class="fa-solid fa-copy text-[9px]"></i> <span id="txtCopyWinCmd">Copy</span>
          </button>
        </div>
        <div class="font-mono text-[10px] text-zinc-300 bg-zinc-900/60 p-2 rounded-lg border border-zinc-800 break-all select-all">
          <code id="winInstallCmd">powershell -ExecutionPolicy Bypass -c "irm https://webscrcpy.vercel.app/install-windows.ps1 | iex"</code>
        </div>
        <p class="text-[10px] text-zinc-500 leading-normal">
          Installs the helper to start automatically with Windows so phones appear under Nearby.
        </p>
      </div>
    </div>

    <p class="text-[10px] text-zinc-600 leading-normal px-1 flex items-start gap-1.5">
      <i class="fa-solid fa-lightbulb text-[9px] mt-0.5 shrink-0"></i>
      <span>Run step 1 once per session. Step 2 is a one-time install.</span>
    </p>
  </div>

  <!-- POPOUT CHANGELOG -->
  <div id="changelogPanel" class="popout closed fixed top-14 right-4 z-40 w-[360px] max-w-[calc(100vw-2rem)] rounded-2xl bg-zinc-900/95 backdrop-blur-xl border border-zinc-800/80 shadow-2xl p-4 space-y-3">
    <div class="flex items-center justify-between px-1">
      <div class="flex items-center gap-2">
        <i class="fa-solid fa-bell text-xs text-zinc-400"></i>
        <span class="text-xs font-semibold text-zinc-200">Changelog</span>
      </div>
      <button id="btnCloseChangelog" class="w-6 h-6 rounded-full text-zinc-400 hover:text-white hover:bg-zinc-800 transition flex items-center justify-center">
        <i class="fa-solid fa-xmark text-xs"></i>
      </button>
    </div>

    <div class="max-h-80 overflow-y-auto term-scroll space-y-3 pr-1">
      <!-- v1.5.1 -->
      <div class="p-3 rounded-xl bg-zinc-950 border border-zinc-800/80 space-y-1.5">
        <div class="flex items-center justify-between">
          <span class="text-xs font-medium text-zinc-200">v1.5.1</span>
          <span class="text-[10px] text-zinc-500">21-11-2026</span>
        </div>
        <ul class="text-[11px] text-zinc-400 space-y-1 list-disc list-inside">
          <li><span class="font-medium text-zinc-300">Wi-Fi setup is a script now:</span> one command per platform — <code class="font-mono text-zinc-300">connect-wifi.sh</code> (macOS/Linux) or <code class="font-mono text-zinc-300">connect-wifi.ps1</code> (Windows). No zip files to download or unzip.</li>
          <li><span class="font-medium text-zinc-300">Organised setup panel:</span> macOS and Windows are now tabs, each showing Step 1 (connect) and Step 2 (keep helper running). The tab matching your OS is selected automatically.</li>
          <li><span class="font-medium text-zinc-300">Works without a cable:</span> the script finds phones already advertising over mDNS and connects straight away.</li>
          <li><span class="font-medium text-zinc-300">Clearer empty state:</span> if the helper is offline, the panel says so instead of showing nothing.</li>
        </ul>
      </div>

      <!-- v1.5.0 -->
      <div class="p-3 rounded-xl bg-zinc-950 border border-zinc-800/80 space-y-1.5">
        <div class="flex items-center justify-between">
          <span class="text-xs font-medium text-zinc-200">v1.5.0</span>
          <span class="text-[10px] text-zinc-500">21-11-2026</span>
        </div>
        <ul class="text-[11px] text-zinc-400 space-y-1 list-disc list-inside">
          <li><span class="font-medium text-zinc-300">No more typing IPs:</span> the helper now does real mDNS discovery, so phones appear by name under <em>Nearby</em> — tap to connect.</li>
          <li><span class="font-medium text-zinc-300">Survives IP changes:</span> saved phones are matched by serial, so a new router-assigned IP is picked up automatically.</li>
          <li><span class="font-medium text-zinc-300">One-tap pairing:</span> the pairing address fills itself in and the helper runs <code class="font-mono text-zinc-300">adb pair</code> — just type the 6-digit code.</li>
          <li><span class="font-medium text-zinc-300">Sleeping phone handling:</span> a 25s authorization timeout recovers the UI instead of hanging on "Connecting".</li>
          <li><span class="font-medium text-zinc-300">Quieter background reconnect:</span> no red banner or panel popups when the phone is off.</li>
        </ul>
      </div>

      <!-- v1.4.0 -->
      <div class="p-3 rounded-xl bg-zinc-950 border border-zinc-800/80 space-y-1.5">
        <div class="flex items-center justify-between">
          <span class="text-xs font-medium text-zinc-500">v1.4.0</span>
          <span class="text-[10px] text-zinc-600">21-11-2026</span>
        </div>
        <ul class="text-[11px] text-zinc-400 space-y-1 list-disc list-inside">
          <li><span class="font-medium text-zinc-300">Auto-detect ADB port:</span> No more checking the port — the helper finds the live port on your phone automatically (instant sweep, ~0.1s).</li>
          <li><span class="font-medium text-zinc-300">Auto-reconnect:</span> The last working phone reconnects on page load.</li>
          <li><span class="font-medium text-zinc-300">Tailscale / VPN support:</span> 100.64.0.0/10 addresses are now accepted alongside LAN IPs.</li>
          <li><span class="font-medium text-zinc-300">ip:port entry:</span> Manual IP field accepts Wireless Debugging ports (e.g. 192.168.1.10:37123).</li>
          <li><span class="font-medium text-zinc-300">Clearer errors:</span> "Nothing listening / not reachable / timed out" with the exact next step.</li>
          <li><span class="font-medium text-zinc-300">USB & wireless side by side:</span> Dedicated "Connect via USB" and "Pair Wireless Debugging" actions.</li>
          <li><span class="font-medium text-zinc-300">Auto-hide UI:</span> Header and side tools fade away and reappear when you move to the screen edge.</li>
          <li><span class="text-zinc-300">Connect helper</span> (<code class="font-mono text-zinc-300">connect-wifi.command</code>) does the whole USB → Wi-Fi handoff in one click.</li>
        </ul>
      </div>
      <!-- v1.3.0 -->
      <div class="p-3 rounded-xl bg-zinc-950 border border-zinc-800/80 space-y-1.5">
        <div class="flex items-center justify-between">
          <span class="text-xs font-medium text-zinc-200">v1.3.0</span>
          <span class="text-[10px] text-zinc-500">05-11-2026</span>
        </div>
        <ul class="text-[11px] text-zinc-400 space-y-1 list-disc list-inside">
          <li><span class="font-medium text-zinc-300">Remote Control Mode:</span> Dedicated TV & Android wireless remote control over Wi-Fi/USB with virtual controls, system keys, and text injector.</li>
          <li><span class="font-medium text-zinc-300">Drag & Drop File Push:</span> Drag files into the window to transfer directly to /sdcard/Download/.</li>
          <li><span class="font-medium text-zinc-300">Screenshot:</span> Capture screen directly to clipboard.</li>
          <li><span class="font-medium text-zinc-300">Performance Profiles:</span> Presets for Gaming, Balanced, and Quality.</li>
        </ul>
      </div>

      <!-- v1.2.0 -->
      <div class="p-3 rounded-xl bg-zinc-950 border border-zinc-800/80 space-y-1.5">
        <div class="flex items-center justify-between">
          <span class="text-xs font-medium text-zinc-300">v1.2.0</span>
          <span class="text-[10px] text-zinc-500">30-10-2026</span>
        </div>
        <ul class="text-[11px] text-zinc-400 space-y-1 list-disc list-inside">
          <li><span class="text-zinc-300 font-medium">Pinch-to-Zoom:</span> Multi-touch zoom support via trackpad pinch, Ctrl+drag, or zoom buttons.</li>
          <li><span class="text-zinc-300 font-medium">Device Management:</span> Remove or forget saved Wi-Fi and paired USB devices.</li>
          <li><span class="text-zinc-300 font-medium">Wi-Fi Helper:</span> 1-click script packages for Mac and Windows wireless connections.</li>
          <li><span class="text-zinc-300 font-medium">Shared Clipboard:</span> Sync clipboard directly with connected device.</li>
        </ul>
      </div>

      <!-- v1.1.0 -->
      <div class="p-3 rounded-xl bg-zinc-950 border border-zinc-800/80 space-y-1.5">
        <div class="flex items-center justify-between">
          <span class="text-xs font-medium text-zinc-400">v1.1.0</span>
          <span class="text-[10px] text-zinc-500">28-10-2026</span>
        </div>
        <ul class="text-[11px] text-zinc-400 space-y-1 list-disc list-inside">
          <li><span class="text-zinc-300 font-medium">Samsung DeX:</span> Desktop mode support for Samsung Galaxy devices.</li>
          <li><span class="text-zinc-300 font-medium">Picture-in-Picture:</span> Floating resizable PiP window (Ctrl+A).</li>
        </ul>
      </div>

      <!-- v1.0.0 -->
      <div class="p-3 rounded-xl bg-zinc-950 border border-zinc-800/80 space-y-1.5">
        <div class="flex items-center justify-between">
          <span class="text-xs font-medium text-zinc-500">v1.0.0</span>
          <span class="text-[10px] text-zinc-600">20-10-2026</span>
        </div>
        <ul class="text-[11px] text-zinc-500 space-y-1 list-disc list-inside">
          <li>Initial release of WebScrcpy (WebUSB, low-latency 60 FPS WebCodecs).</li>
        </ul>
      </div>
    </div>
  </div>

  <!-- POPOUT DEVICE PICKER -->
  <div id="devicePanel" class="popout closed fixed top-14 right-4 z-40 w-[300px] max-w-[calc(100vw-2rem)] rounded-2xl bg-zinc-900/95 backdrop-blur-xl border border-zinc-800/80 shadow-2xl p-3 space-y-2">
    <div class="flex items-center justify-between px-1">
      <span class="text-xs font-semibold text-zinc-200">Select Device</span>
      <button id="btnCloseDevices" class="w-6 h-6 rounded-full text-zinc-400 hover:text-white hover:bg-zinc-800 transition flex items-center justify-center">
        <i class="fa-solid fa-xmark text-xs"></i>
      </button>
    </div>
    <div id="deviceList" class="space-y-1"></div>
    <button id="btnUsbConnect" class="w-full h-8 rounded-xl border border-dashed border-zinc-700 text-zinc-400 hover:text-white hover:border-zinc-500 text-xs transition flex items-center justify-center gap-2">
      <i class="fa-brands fa-usb text-[10px]"></i> Connect via USB
    </button>
    <button id="btnPairDevice" class="w-full h-8 rounded-xl border border-dashed border-zinc-700 text-zinc-400 hover:text-white hover:border-zinc-500 text-xs transition flex items-center justify-center gap-2">
      <i class="fa-solid fa-link text-[10px]"></i> Pair Wireless Debugging
    </button>
    <form id="formPair" class="hidden space-y-1.5 px-1 py-1">
      <p class="text-[10px] text-zinc-500 leading-snug">Phone → Developer options → Wireless debugging → "Pair device with pairing code".</p>
      <div class="flex gap-1.5">
        <input type="text" id="inputPairAddr" placeholder="192.168.1.10:37123" class="flex-[2] min-w-0 bg-zinc-950 border border-zinc-800 rounded-lg px-2 py-1 text-xs text-zinc-200 font-mono placeholder:text-zinc-700 focus:outline-none focus:border-zinc-600">
        <input type="text" id="inputPairCode" inputmode="numeric" maxlength="6" placeholder="123456" class="flex-1 min-w-0 bg-zinc-950 border border-zinc-800 rounded-lg px-2 py-1 text-xs text-zinc-200 font-mono tracking-widest placeholder:text-zinc-700 focus:outline-none focus:border-zinc-600">
        <button type="submit" id="btnPairSubmit" class="px-2.5 py-1 rounded-lg bg-zinc-800 hover:bg-zinc-700 text-zinc-200 text-xs font-medium shrink-0">Pair</button>
      </div>
      <div id="pairStatus" class="text-[10px] text-zinc-500 font-mono hidden"></div>
    </form>
    <div class="space-y-1.5 border-t border-zinc-800/80 pt-2">
      <div class="flex items-center justify-between px-1">
        <span class="text-[11px] text-zinc-400 font-medium">Wi-Fi Devices</span>
        <button id="btnToggleManualIp" type="button" class="text-[10px] text-zinc-400 hover:text-zinc-200 transition">+ Manual IP</button>
      </div>
      <form id="formManualIp" class="hidden flex gap-1.5 px-1 py-1">
        <input type="text" id="inputManualIp" placeholder="192.168.1.10 or ip:port" class="flex-1 min-w-0 bg-zinc-950 border border-zinc-800 rounded-lg px-2 py-1 text-xs text-zinc-200 font-mono placeholder:text-zinc-700 focus:outline-none focus:border-zinc-600">
        <button type="submit" class="px-2.5 py-1 rounded-lg bg-zinc-800 hover:bg-zinc-700 text-zinc-200 text-xs font-medium">Connect</button>
      </form>
      <div id="wifiList" class="space-y-1"></div>
    </div>
  </div>

  <!-- POPOUT SETTINGS PANEL -->
  <div id="settingsPanel" class="popout closed fixed top-14 right-4 z-40 w-[340px] max-w-[calc(100vw-2rem)] rounded-2xl bg-zinc-900/95 backdrop-blur-xl border border-zinc-800/80 shadow-2xl p-4 space-y-4">
    <div class="flex items-center justify-between">
      <span class="text-xs font-semibold text-zinc-200">Settings</span>
      <button id="btnCloseSettings" class="w-6 h-6 rounded-full text-zinc-400 hover:text-white hover:bg-zinc-800 transition flex items-center justify-center">
        <i class="fa-solid fa-xmark text-xs"></i>
      </button>
    </div>

    <div id="dexModeRow" class="hidden space-y-1.5">
      <span class="text-[11px] font-medium text-zinc-400">Display Mode</span>
      <div class="grid grid-cols-2 gap-1 p-1 rounded-xl bg-zinc-950 border border-zinc-800/60 text-xs">
        <button type="button" id="setMirror" class="py-1.5 rounded-lg text-zinc-400 hover:text-white transition">Mirror</button>
        <button type="button" id="setDex" class="py-1.5 rounded-lg text-zinc-400 hover:text-white transition">DeX</button>
      </div>
    </div>

    <!-- Quick Performance Profiles -->
    <div class="space-y-1.5">
      <div class="flex items-center justify-between text-[11px]">
        <span class="text-zinc-400 font-medium">Quality Profile</span>
        <span id="txtActiveProfile" class="text-zinc-300 font-mono text-[10px]">Balanced</span>
      </div>
      <div class="grid grid-cols-3 gap-1 p-1 rounded-xl bg-zinc-950 border border-zinc-800/60 text-xs text-center">
        <button type="button" id="profGaming" class="py-1.5 px-1 rounded-lg text-zinc-400 hover:text-white transition flex flex-col items-center gap-0.5">
          <span class="font-medium text-[11px]">Gaming</span>
          <span class="text-[9px] text-zinc-500 font-mono">720p · 4M</span>
        </button>
        <button type="button" id="profBalanced" class="py-1.5 px-1 rounded-lg bg-zinc-800 text-white font-medium transition flex flex-col items-center gap-0.5">
          <span class="font-medium text-[11px]">Balanced</span>
          <span class="text-[9px] text-zinc-300 font-mono">1080p · 8M</span>
        </button>
        <button type="button" id="profQuality" class="py-1.5 px-1 rounded-lg text-zinc-400 hover:text-white transition flex flex-col items-center gap-0.5">
          <span class="font-medium text-[11px]">Quality</span>
          <span class="text-[9px] text-zinc-500 font-mono">1080p · 16M</span>
        </button>
      </div>
    </div>

    <div class="space-y-1.5">
      <span class="text-[11px] font-medium text-zinc-400">Resolution</span>
      <div class="grid grid-cols-3 gap-1 p-1 rounded-xl bg-zinc-950 border border-zinc-800/60 text-xs">
        <button onclick="setResolution('1080p')" id="res1080" class="py-1.5 rounded-lg text-zinc-400 hover:text-white transition">1080p</button>
        <button onclick="setResolution('720p')" id="res720" class="py-1.5 rounded-lg text-zinc-400 hover:text-white transition">720p</button>
        <button onclick="setResolution('480p')" id="res480" class="py-1.5 rounded-lg text-zinc-400 hover:text-white transition">480p</button>
      </div>
    </div>

    <div class="space-y-1.5">
      <div class="flex justify-between text-[11px]">
        <span class="text-zinc-400 font-medium">Bitrate</span>
        <span id="txtBitrate" class="font-mono text-zinc-300">8 Mbps</span>
      </div>
      <input type="range" id="rangeBitrate" min="2" max="16" value="8" step="2" class="w-full h-1 cursor-pointer bg-zinc-800 rounded-lg appearance-none">
    </div>

    <div class="space-y-1.5">
      <div class="flex justify-between text-[11px]">
        <span class="text-zinc-400 font-medium">Max Frame Rate</span>
        <span id="txtFps" class="font-mono text-zinc-300">60 FPS</span>
      </div>
      <input type="range" id="rangeFps" min="15" max="60" value="60" step="15" class="w-full h-1 cursor-pointer bg-zinc-800 rounded-lg appearance-none">
    </div>

    <div class="space-y-2 text-xs text-zinc-300 pt-1">
      <label class="flex items-center justify-between cursor-pointer">
        <span class="text-zinc-400">Stay awake</span>
        <input type="checkbox" id="chkStayAwake" checked class="accent-zinc-300 rounded">
      </label>
      <label class="flex items-center justify-between cursor-pointer">
        <span class="text-zinc-400">Turn off phone screen</span>
        <input type="checkbox" id="chkTurnOffScreen" checked class="accent-zinc-300 rounded">
      </label>
    </div>

    <div class="border-t border-zinc-800/80 pt-3 space-y-2">
      <div class="flex items-center justify-between">
        <span class="text-[11px] font-medium text-zinc-400">ADB Terminal</span>
        <button id="btnClearTerm" class="text-[11px] text-zinc-500 hover:text-zinc-300 transition">Clear</button>
      </div>
      <div id="termOutput" class="h-36 overflow-y-auto term-scroll font-mono text-[11px] leading-relaxed space-y-0.5 rounded-xl bg-zinc-950 border border-zinc-800/80 p-2.5"></div>
      <form id="termForm" class="flex gap-2">
        <input type="text" id="termInput" placeholder="getprop ro.product.model" class="flex-1 min-w-0 bg-zinc-950 border border-zinc-800 rounded-lg px-2.5 py-1.5 text-[11px] text-zinc-200 font-mono placeholder:text-zinc-700 focus:outline-none focus:border-zinc-600">
        <button type="submit" class="px-3 rounded-lg bg-zinc-800 hover:bg-zinc-700 text-zinc-200 text-[11px] font-medium transition">Run</button>
      </form>
    </div>
  </div>

  <!-- POPOUT: SECOND SCREEN -->
  <div id="secondScreenPanel" class="popout closed fixed top-14 right-4 z-40 w-[380px] max-w-[calc(100vw-2rem)] rounded-2xl bg-zinc-900/95 backdrop-blur-xl border border-zinc-800/80 shadow-2xl p-4 space-y-3.5">
    <div class="flex items-center justify-between px-1">
      <div class="flex items-center gap-2">
        <i class="fa-solid fa-display text-xs text-zinc-400"></i>
        <span class="text-xs font-semibold text-zinc-200">Second Screen</span>
      </div>
      <button id="btnCloseSecondScreen" class="w-6 h-6 rounded-full text-zinc-400 hover:text-white hover:bg-zinc-800 transition flex items-center justify-center">
        <i class="fa-solid fa-xmark text-xs"></i>
      </button>
    </div>

    <p class="text-[11px] text-zinc-500 leading-relaxed px-1">
      Turn a phone or tablet into a second monitor for this Mac over a USB cable. No Wi-Fi needed.
    </p>

    <!-- Not supported banner (shown on non-macOS via the bridge's 501) -->
    <div id="secondScreenUnsupported" class="hidden rounded-xl bg-zinc-950 border border-zinc-800/80 p-3 text-[11px] text-zinc-400 leading-relaxed">
      Second-screen mode is currently macOS only.
    </div>

    <!-- Permission status -->
    <div id="secondScreenPerms" class="hidden rounded-xl bg-zinc-950 border border-zinc-800/80 p-3 space-y-2">
      <span class="text-[11px] font-medium text-zinc-300 flex items-center gap-1.5">
        <i class="fa-solid fa-shield-halved text-[10px] text-zinc-400"></i> macOS permissions
      </span>
      <div id="secondScreenPermRows" class="space-y-1.5"></div>
    </div>

    <!-- Start -->
    <div class="rounded-xl bg-zinc-950 border border-zinc-800/80 p-3 space-y-2">
      <span class="text-xs font-medium text-zinc-300 flex items-center gap-1.5">
        <span class="w-4 h-4 rounded-full bg-zinc-800 text-zinc-400 text-[9px] font-semibold flex items-center justify-center shrink-0">1</span>
        Plug in the device
      </span>
      <p class="text-[10px] text-zinc-500 leading-normal pl-5">
        Connect a phone or tablet by USB. Unlock it and allow USB debugging when prompted.
      </p>
    </div>

    <div class="rounded-xl bg-zinc-950 border border-zinc-800/80 p-3 space-y-2">
      <div class="flex items-center justify-between">
        <span class="text-xs font-medium text-zinc-300 flex items-center gap-1.5">
          <span class="w-4 h-4 rounded-full bg-zinc-800 text-zinc-400 text-[9px] font-semibold flex items-center justify-center shrink-0">2</span>
          Start from Terminal
        </span>
        <button id="btnCopySecondScreen" type="button" class="text-[10px] text-zinc-300 hover:text-white px-2 py-0.5 rounded-md bg-zinc-900 border border-zinc-700 hover:border-zinc-500 transition flex items-center gap-1 shrink-0">
          <i class="fa-solid fa-copy text-[9px]"></i> <span id="txtCopySecondScreen">Copy</span>
        </button>
      </div>
      <div class="font-mono text-[10px] text-zinc-300 bg-zinc-900/60 p-2 rounded-lg border border-zinc-800 break-all select-all">
        <code id="secondScreenCmd">curl -fsSL https://webscrcpy.vercel.app/second-screen.sh | bash</code>
      </div>
      <p class="text-[10px] text-zinc-500 leading-normal">
        Finds the device, wires it over USB, and opens the second-screen page on it. Or open this on the device directly:
      </p>
      <div class="font-mono text-[10px] text-zinc-400 bg-zinc-900/60 p-2 rounded-lg border border-zinc-800 break-all select-all">
        <code id="secondScreenUrl">http://127.0.0.1:8765/second-screen.html</code>
      </div>
    </div>

    <div class="rounded-xl bg-zinc-950 border border-zinc-800/80 p-3 space-y-1.5">
      <span class="text-[11px] font-medium text-zinc-400">How it works</span>
      <ul class="text-[10px] text-zinc-500 leading-relaxed space-y-1 pl-1">
        <li>• <span class="text-zinc-400">Mirror</span> — your Mac's screen is shown on the device.</li>
        <li>• <span class="text-zinc-400">Control</span> — taps, drags, scrolls and keys go back to the Mac.</li>
        <li>• <span class="text-zinc-400">USB only</span> — disconnect USB Mirror before running the launcher. Keep native adb running while using Second Screen.</li>
      </ul>
    </div>
  </div>

  <!-- POPOUT: SHARE — text/files between this Mac and any other device -->
  <div id="sharePanel" class="popout closed fixed top-14 right-4 z-40 w-[420px] max-w-[calc(100vw-2rem)] max-h-[calc(100vh-6rem)] rounded-2xl bg-zinc-900/95 backdrop-blur-xl border border-zinc-800/80 shadow-2xl p-4 space-y-3 flex flex-col overflow-hidden">
    <div class="flex items-center justify-between px-1">
      <div class="flex items-center gap-2">
        <i class="fa-solid fa-right-left text-xs text-zinc-400"></i>
        <span class="text-xs font-semibold text-zinc-200">Share</span>
        <span class="text-[10px] text-zinc-500">Encrypted · any device</span>
      </div>
      <button id="btnCloseShare" class="w-6 h-6 rounded-full text-zinc-400 hover:text-white hover:bg-zinc-800 transition flex items-center justify-center">
        <i class="fa-solid fa-xmark text-xs"></i>
      </button>
    </div>

    <div class="rounded-xl bg-zinc-950 border border-zinc-800/80 p-3 space-y-2">
      <label for="sharePairCode" class="text-xs text-zinc-300">Private pairing code</label>
      <input id="sharePairCode" type="password" autocomplete="off" autocapitalize="off" spellcheck="false" placeholder="Enter the same code on each device" class="w-full bg-zinc-900 border border-zinc-700 rounded-lg p-2 text-xs text-zinc-200">
      <div class="flex gap-2 text-xs"><button id="btnShareGenerate" class="bg-zinc-800 rounded px-2 py-1">Create code</button><button id="btnShareJoin" class="bg-zinc-100 text-zinc-900 rounded px-2 py-1">Pair</button><button id="btnShareLeave" class="bg-zinc-800 rounded px-2 py-1">Unpair</button></div>
      <div id="sharePairStatus" class="text-[10px] text-zinc-400">Create a code on one device and enter it on another. Keep it private.</div>
    </div>
    <!-- Text -->
    <div class="rounded-xl bg-zinc-950 border border-zinc-800/80 p-3 space-y-2">
      <div class="flex items-center justify-between">
        <span class="text-[11px] font-medium text-zinc-300">Text</span>
        <div class="flex items-center gap-1.5">
          <button id="btnSharePaste" type="button" class="text-[10px] px-2 py-1 rounded-md bg-zinc-900 border border-zinc-700 hover:border-zinc-500 text-zinc-300 hover:text-white transition">Paste from clipboard</button>
          <button id="btnShareSendText" type="button" class="text-[10px] px-2.5 py-1 rounded-md bg-zinc-100 text-zinc-900 hover:bg-white font-medium transition">Send</button>
        </div>
      </div>
      <textarea id="shareText" rows="3" placeholder="Type or paste text here, then Send. Open this page on the other device and copy it back."
        class="w-full bg-zinc-900/60 border border-zinc-800 rounded-lg px-2.5 py-2 text-[11px] text-zinc-200 placeholder:text-zinc-600 focus:outline-none focus:border-zinc-600 resize-none font-mono"></textarea>
    </div>

    <!-- Files / folders -->
    <div class="rounded-xl bg-zinc-950 border border-zinc-800/80 p-3 space-y-2">
      <div class="flex items-center justify-between">
        <span class="text-[11px] font-medium text-zinc-300">Files & folders</span>
        <div class="flex items-center gap-1.5">
          <button id="btnSharePickFiles" type="button" class="text-[10px] px-2 py-1 rounded-md bg-zinc-900 border border-zinc-700 hover:border-zinc-500 text-zinc-300 hover:text-white transition">Choose files</button>
          <button id="btnSharePickFolder" type="button" class="text-[10px] px-2 py-1 rounded-md bg-zinc-900 border border-zinc-700 hover:border-zinc-500 text-zinc-300 hover:text-white transition">Choose folder</button>
        </div>
      </div>
      <div id="shareDrop" class="border border-dashed border-zinc-700/80 rounded-lg px-3 py-4 text-center text-[10px] text-zinc-500 cursor-pointer hover:border-zinc-500 hover:text-zinc-300 transition select-none">
        …or drop files / a folder here
      </div>
      <input id="shareFileInput" type="file" multiple class="hidden">
      <input id="shareFolderInput" type="file" webkitdirectory multiple class="hidden">
      <div id="shareUpload" class="hidden text-[10px] text-zinc-400"><span id="shareUploadLabel"></span></div>
    </div>

    <!-- Shared items list -->
    <div id="shareList" class="flex-1 min-h-0 overflow-y-auto term-scroll space-y-1.5 pr-1"></div>

    <div class="flex items-center justify-between text-[10px] text-zinc-600 px-1">
      <span id="shareFoot">Encrypted · 24h expiry · 3 MiB/item · 20 items</span>
      <button id="btnShareRefresh" type="button" title="Refresh" class="text-zinc-500 hover:text-zinc-200 transition"><i class="fa-solid fa-rotate text-[10px]"></i></button>
    </div>
  </div>

  <script type="module" src="./app.js"></script>
</body>
</html>
APP_PAGE_EOF

cat << 'APP_JS_EOF' > "$INSTALL_DIR/app.js"
import {
      Adb,
      AdbDaemonTransport,
      AdbDaemonWebUsbDeviceManager,
      AdbDaemonWebUsbDevice,
      AdbWebCredentialStore,
      AdbScrcpyClient,
      AdbScrcpyOptionsLatest,
      DefaultServerPath,
      AndroidMotionEventAction,
      AndroidMotionEventButton,
      AndroidKeyEventAction,
      AndroidScreenPowerMode,
      ScrcpyPointerId,
      WebCodecsVideoDecoder,
      WebGLVideoFrameRenderer,
      BitmapVideoFrameRenderer,
    } from './tango-bundle.js';

    // Must match the scrcpy version the bundled @yume-chan/adb-scrcpy targets (3.3.3).
    const SERVER_FILE = './scrcpy-server-v3.3.3';
    const AUTH_TIMEOUT_MS = 25000;

    function withTimeout(promise, ms, error) {
      return new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(error), ms);
        promise.then(
          (value) => { clearTimeout(timer); resolve(value); },
          (err) => { clearTimeout(timer); reject(err); },
        );
      });
    }
    const MAX_SIZE = { '1080p': 2400, '720p': 1600, '480p': 1040 };
    const KEY_MAP = {
      Enter: 66, Backspace: 67, Delete: 112, Tab: 61, Escape: 4,
      ArrowUp: 19, ArrowDown: 20, ArrowLeft: 21, ArrowRight: 22,
    };

    const state = {
      adb: null,
      client: null,
      decoder: null,
      connecting: false,
      link: null,
      usbDevice: null,
      wifiHost: null,
      wifiSerial: null,
      wifiPhones: [],
      discovered: [],
      discoverError: '',
      wifiHandoff: false,
      wifiError: '',
      resolution: '1080p',
      bitrate: 8,
      fps: 60,
      lastFrames: 0,
      displayMode: 'mirror',
      viewMode: 'mirror',
      hasDex: false,
      oneUi: 0,
    };
    let mirrorRestarting = false;

    const credentialStore = new AdbWebCredentialStore('Tango WebScrcpy');

    const btnWebUsbConnect = document.getElementById('btnWebUsbConnect');
    const termOutput = document.getElementById('termOutput');
    const termForm = document.getElementById('termForm');
    const termInput = document.getElementById('termInput');
    const idleView = document.getElementById('idleView');
    const statusDot = document.getElementById('statusDot');
    const settingsPanel = document.getElementById('settingsPanel');
    const btnSettings = document.getElementById('btnSettings');
    const secondScreenPanel = document.getElementById('secondScreenPanel');
    const btnSecondScreen = document.getElementById('btnSecondScreen');    const btnPip = document.getElementById('btnPip');
    const btnFullscreen = document.getElementById('btnFullscreen');
    let pipWindow = null;
    let pipStream = null;
    let pipCaptureCanvas = null;
    let pipSizeKey = '';
    let pipMinimized = false;
    let pipRestoreSize = null;
    let pipPreferredSize = null;
    let pipGeneration = 0;
    let pipClosedMinimized = false;
    let pipAspectTimer = null;
    let pipBezelSize = null;
    let pipSettledSize = null;
    let pipTrimFromUs = false;
    let pipBrightness = 100;
    let fitScreen = false;
    let pipFill = false;
    let pipDockOpen = false;
    let pipDockTimer = null;
    const PIP_DOCK = { width: 340, height: 60 };
    // Chrome refuses a document PiP window narrower than 240 or shorter than 52.
    const PIP_DOCK_DOT = { width: 240, height: 52 };
    const devicePanel = document.getElementById('devicePanel');
    const deviceList = document.getElementById('deviceList');
    const downloadPanel = document.getElementById('downloadPanel');
    const btnDownloadHelper = document.getElementById('btnDownloadHelper');
    const changelogPanel = document.getElementById('changelogPanel');
    const btnChangelog = document.getElementById('btnChangelog');
    const txtDeviceName = document.getElementById('txtDeviceName');
    const badgeFps = document.getElementById('badgeFps');
    const badgeRes = document.getElementById('badgeRes');
    const chkStayAwake = document.getElementById('chkStayAwake');
    const chkTurnOffScreen = document.getElementById('chkTurnOffScreen');
    let videoCanvas = document.getElementById('videoCanvas');

    function logTerm(msg, type = 'normal') {
      const line = document.createElement('div');
      const timeStr = new Date().toLocaleTimeString([], { hour12: false, hour: '2-digit', minute: '2-digit', second: '2-digit' });

      const color = {
        success: 'text-emerald-400',
        warn: 'text-amber-400',
        error: 'text-rose-400',
        system: 'text-zinc-400',
      }[type] ?? 'text-zinc-300';
      line.className = `${color} whitespace-pre-wrap break-words`;

      const time = document.createElement('span');
      time.className = 'text-zinc-700 select-none';
      time.textContent = `${timeStr} `;
      line.appendChild(time);
      line.appendChild(document.createTextNode(msg));
      termOutput.appendChild(line);
      termOutput.scrollTop = termOutput.scrollHeight;

      if (type === 'error' && !state.quiet) toggleSettings(true);
      if (!state.quiet && (type === 'error' || type === 'warn')) showErrorBanner(msg, type);
    }

    let errorBannerTimer = null;
    function showErrorBanner(msg, type = 'error') {
      const banner = document.getElementById('errorBanner');
      const text = document.getElementById('errorBannerText');
      if (!banner || !text) return;
      text.textContent = msg.split('\n')[0];
      banner.classList.remove('hidden');
      banner.classList.toggle('bg-amber-950/90', type === 'warn');
      banner.classList.toggle('border-amber-800/80', type === 'warn');
      banner.querySelector('i')?.classList.toggle('text-amber-400', type === 'warn');
      clearTimeout(errorBannerTimer);
      errorBannerTimer = setTimeout(() => banner.classList.add('hidden'), 8000);
    }
    document.getElementById('btnErrorClose')?.addEventListener('click', () => {
      document.getElementById('errorBanner')?.classList.add('hidden');
    });

    function toggleSettings(open = settingsPanel.classList.contains('closed')) {
      if (open) {
        toggleDevices(false);
        toggleDownload(false);
        toggleChangelog(false);
        toggleSecondScreen(false);
      }
      settingsPanel.classList.toggle('closed', !open);
      btnSettings.classList.toggle('bg-zinc-800', open);
      btnSettings.classList.toggle('text-white', open);
    }

    function toggleDevices(open = devicePanel.classList.contains('closed')) {
      if (open) {
        toggleSettings(false);
        toggleDownload(false);
        toggleChangelog(false);
        toggleSecondScreen(false);
        refreshDeviceList();
        // Show nearby phones immediately — no IP typing needed.
        refreshDiscovered(true).catch(() => {});
      }
      devicePanel.classList.toggle('closed', !open);
    }

    function toggleDownload(open = downloadPanel.classList.contains('closed')) {
      if (open) {
        toggleSettings(false);
        toggleDevices(false);
        toggleChangelog(false);
        toggleSecondScreen(false);
        guessPlatform();
      }
      downloadPanel.classList.toggle('closed', !open);
      btnDownloadHelper.classList.toggle('ring-2', open);
      btnDownloadHelper.classList.toggle('ring-blue-400', open);
    }

    function toggleChangelog(open = changelogPanel.classList.contains('closed')) {
      if (open) {
        toggleSettings(false);
        toggleDevices(false);
        toggleDownload(false);
        toggleSecondScreen(false);
        const badge = document.getElementById('changelogBadge');
        if (badge) badge.classList.add('hidden');
      }
      changelogPanel.classList.toggle('closed', !open);
      btnChangelog.classList.toggle('bg-zinc-800', open);
      btnChangelog.classList.toggle('text-white', open);
    }

    async function refreshSecondScreenPerms() {
      const unsupported = document.getElementById('secondScreenUnsupported');
      const permsBox = document.getElementById('secondScreenPerms');
      const rows = document.getElementById('secondScreenPermRows');
      if (!permsBox || !rows) return;
      try {
        const res = await fetch(`${bridgeBase()}/screen/permissions`, { cache: 'no-store' });
        if (res.status === 501) {
          unsupported.classList.remove('hidden');
          permsBox.classList.add('hidden');
          return;
        }
        if (!res.ok) throw new Error('Permission check unavailable from this address. Open the local bridge on the Mac or use the USB tunnel.');
        unsupported.classList.add('hidden');
        const info = await res.json();
        const items = [
          ['Screen Recording', info.screenRecording],
          ['Accessibility', info.accessibility],
        ];
        rows.innerHTML = items.map(([name, ok]) =>
          `<div class="flex items-center gap-2 text-[11px]">
            <span class="w-1.5 h-1.5 rounded-full ${ok ? 'bg-emerald-400' : 'bg-amber-400'}"></span>
            <span class="text-zinc-300">${name}</span>
            <span class="text-zinc-500">${ok ? 'allowed' : 'needs approval on the Mac'}</span>
          </div>`).join('');
        permsBox.classList.remove('hidden');
      } catch (err) {
        unsupported.classList.add('hidden');
        rows.textContent = err instanceof TypeError ? 'Cannot reach the bridge. Start the helper on the Mac and try again.' : err.message;
        permsBox.classList.remove('hidden');
      }
    }

    function toggleSecondScreen(open = secondScreenPanel.classList.contains('closed')) {
      if (open) {
        toggleSettings(false);
        toggleDevices(false);
        toggleDownload(false);
        toggleChangelog(false);
        refreshSecondScreenPerms().catch(() => {});
      }
      secondScreenPanel.classList.toggle('closed', !open);
      btnSecondScreen.classList.toggle('bg-zinc-800', open);
      btnSecondScreen.classList.toggle('text-white', open);
    }

    // ------------------------------------------------------------ share
    const sharePanel = document.getElementById('sharePanel');
    const btnShare = document.getElementById('btnShare');
    const shareBadge = document.getElementById('shareBadge');
    const servedByBridge = !!document.querySelector('meta[name="webscrcpy-bridge"]');

    function escapeShareText(value) {
      return String(value).replace(/[&<>]/g, (ch) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;' })[ch]);
    }

    function fmtBytes(n) {
      if (n < 1024) return `${n} B`;
      if (n < 1048576) return `${(n / 1024).toFixed(1)} KB`;
      if (n < 1073741824) return `${(n / 1048576).toFixed(1)} MB`;
      return `${(n / 1073741824).toFixed(2)} GB`;
    }

    const shareLimit = 3 * 1024 * 1024;
    let shareSession = null;
    let pairingAttempt = 0;
    const shareCode = document.getElementById('sharePairCode');
    const shareStatus = document.getElementById('sharePairStatus');
    const shareEncoder = new TextEncoder();
    const shareDecoder = new TextDecoder();
    function shareEncode(bytes) {
      let s = '';
      for (let i = 0; i < bytes.length; i += 8192) s += String.fromCharCode(...bytes.subarray(i, i + 8192));
      return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
    }
    function shareDecode(s) { return Uint8Array.from(atob(s.replace(/-/g, '+').replace(/_/g, '/')), c => c.charCodeAt(0)); }
    async function pairShare(code) {
      const attempt = ++pairingAttempt;
      if (servedByBridge) throw new Error('Open https://webscrcpy.vercel.app on all devices to pair.');
      if (!crypto.subtle) throw new Error('Open https://webscrcpy.vercel.app to use encrypted Share.');
      if (!/^[A-Za-z0-9_-]{43}$/.test(code) || shareDecode(code).length !== 32) throw new Error('Enter a complete generated pairing code.');
      const seed = shareDecode(code);
      const master = await crypto.subtle.importKey('raw', seed, 'HKDF', false, ['deriveBits', 'deriveKey']);
      const params = (info) => ({ name: 'HKDF', hash: 'SHA-256', salt: shareEncoder.encode('webscrcpy-share-v1'), info: shareEncoder.encode(info) });
      const mailbox = Array.from(new Uint8Array(await crypto.subtle.deriveBits(params('mailbox'), master, 256)), b => b.toString(16).padStart(2, '0')).join('');
      const key = await crypto.subtle.deriveKey(params('encryption'), master, { name: 'AES-GCM', length: 256 }, false, ['encrypt', 'decrypt']);
      const session = { mailbox, key };
      await cloudShare(session);
      if (attempt !== pairingAttempt) return false;
      shareSession = session;
      shareStatus.textContent = 'Paired. Enter the same code on your other devices.';
      refreshShareList();
      return true;
    }
    async function shareSeal(session, bytes, kind) {
      const iv = crypto.getRandomValues(new Uint8Array(12));
      const encrypted = await crypto.subtle.encrypt({ name: 'AES-GCM', iv, additionalData: shareEncoder.encode(kind) }, session.key, bytes);
      return shareEncode(new Uint8Array(await new Blob([iv, encrypted]).arrayBuffer()));
    }
    async function shareOpen(session, value, kind) {
      const bytes = shareDecode(value);
      return crypto.subtle.decrypt({ name: 'AES-GCM', iv: bytes.slice(0, 12), additionalData: shareEncoder.encode(kind) }, session.key, bytes.slice(12));
    }
    async function cloudShare(session, id = '', options = {}) {
      const res = await fetch(`/api/share${id ? '?id=' + encodeURIComponent(id) : ''}`, { cache: 'no-store', ...options, headers: { 'x-share-mailbox': session.mailbox, ...options.headers } });
      if (!res.ok) {
        const body = await res.json().catch(() => ({}));
        throw new Error(body.message || `Cloud Share returned ${res.status}`);
      }
      return res.json();
    }
    async function shareApi(path, options = {}) {
      if (servedByBridge) throw new Error('Open https://webscrcpy.vercel.app on all devices to use Cloud Share.');
      const session = shareSession;
      if (!session) throw new Error('Create or enter a pairing code first.');
      const url = new URL(path, location.origin);
      const id = url.pathname.split('/')[2] || '';
      if (options.method === 'POST') {
        const isText = id === 'text';
        const text = isText ? JSON.parse(options.body) : null;
        const blob = isText ? new Blob([text.text]) : options.body;
        if (blob.size > shareLimit) throw new Error('Cloud Share limit is 3 MiB per item.');
        const meta = { kind: isText ? 'text' : 'file', name: String(isText ? text.name : url.searchParams.get('name') || 'file').slice(0, 200), size: blob.size, at: Date.now() };
        const [encryptedMeta, data] = await Promise.all([shareSeal(session, shareEncoder.encode(JSON.stringify(meta)), 'meta'), shareSeal(session, await blob.arrayBuffer(), 'data')]);
        return Response.json(await cloudShare(session, '', { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ meta: encryptedMeta, data }) }));
      }
      if (options.method === 'DELETE') return Response.json(await cloudShare(session, id, { method: 'DELETE' }));
      if (id) return new Response(await shareOpen(session, (await cloudShare(session, id)).data, 'data'));
      const result = await cloudShare(session);
      const items = await Promise.all(result.items.map(async item => {
        if (!/^[a-f0-9-]{36}$/.test(item.id)) throw new Error('Invalid item ID.');
        const meta = JSON.parse(shareDecoder.decode(await shareOpen(session, item.meta, 'meta')));
        return { ...meta, id: item.id };
      }));
      if (session !== shareSession) throw new Error('Pairing changed. Refresh the list.');
      return Response.json({ items });
    }
    document.getElementById('btnShareGenerate').onclick = () => {
      shareCode.value = shareEncode(crypto.getRandomValues(new Uint8Array(32)));
      shareCode.type = 'text';
      pairShare(shareCode.value).catch(err => { shareStatus.textContent = err.message; });
    };
    document.getElementById('btnShareJoin').onclick = () => pairShare(shareCode.value.trim()).then(paired => { if (paired) shareCode.type = 'password'; }).catch(err => { shareStatus.textContent = err.message; });
    document.getElementById('btnShareLeave').onclick = () => { pairingAttempt++; shareSession = null; shareCode.value = ''; shareCode.type = 'password'; shareStatus.textContent = 'Unpaired.'; refreshShareList(); };

    async function refreshShareList() {
      const list = document.getElementById('shareList');
      if (!list) return;
      const session = shareSession;
      try {
        const res = await shareApi('/share');
        const body = await res.json();
        const items = body.items || [];
        shareBadge.classList.toggle('hidden', !items.length);
        if (!items.length) {
          list.innerHTML = '<div class="text-[10px] text-zinc-600 text-center py-4">Nothing shared yet. Send text or drop a file above.</div>';
          return;
        }
        list.innerHTML = items.map((item) => {
          const when = new Date(item.at).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
          const icon = item.kind === 'text' ? 'fa-font' : 'fa-file';
          const actions = item.kind === 'text'
            ? `<button data-copy="${item.id}" class="text-[10px] px-2 py-1 rounded-md bg-zinc-800 hover:bg-zinc-700 text-zinc-200 transition shrink-0">Copy</button>`
            : `<button data-save="${item.id}" class="text-[10px] px-2 py-1 rounded-md bg-zinc-800 hover:bg-zinc-700 text-zinc-200 transition shrink-0">Save</button>`;
          return `<div class="flex items-center gap-2 rounded-lg bg-zinc-950 border border-zinc-800/80 px-2.5 py-2">
            <i class="fa-solid ${icon} text-[10px] text-zinc-500 shrink-0"></i>
            <div class="flex-1 min-w-0">
              <div class="text-[11px] text-zinc-200 truncate">${escapeShareText(item.name)}</div>
              <div class="text-[9px] text-zinc-500">${fmtBytes(item.size)} · ${when}${item.kind === 'text' ? ' · text' : ''}</div>
            </div>
            ${actions}
            <button data-del="${item.id}" title="Remove" class="text-zinc-600 hover:text-red-400 transition shrink-0"><i class="fa-solid fa-xmark text-[10px]"></i></button>
          </div>`;
        }).join('');
        list.querySelectorAll('[data-save]').forEach(btn => btn.onclick = async () => {
          try {
            const item = items.find(i => i.id === btn.dataset.save);
            const blob = await (await shareApi(`/share/${item.id}`)).blob();
            const url = URL.createObjectURL(blob);
            const link = document.createElement('a'); link.href = url; link.download = item.name; link.click();
            setTimeout(() => URL.revokeObjectURL(url), 60000);
          } catch (err) { alert(err.message); }
        });
        list.querySelectorAll('[data-copy]').forEach((btn) => {
          btn.addEventListener('click', async () => {
            try {
              const raw = await (await shareApi(`/share/${btn.dataset.copy}/raw`)).text();
              try { await navigator.clipboard.writeText(raw); btn.textContent = 'Copied'; }
              catch { window.prompt('Copy this shared text:', raw); }
            } catch (err) { alert(err.message); }
            setTimeout(() => { btn.textContent = 'Copy'; }, 2000);
          });
        });
        list.querySelectorAll('[data-del]').forEach((btn) => {
          btn.addEventListener('click', async () => {
            await shareApi(`/share/${btn.dataset.del}`, { method: 'DELETE' }).catch(() => {});
            refreshShareList();
          });
        });
      } catch (err) {
        if (session !== shareSession) return;
        shareBadge.classList.add('hidden');
        list.innerHTML = `<div class="text-[10px] text-red-400/80 text-center py-4">${escapeShareText(err.message)}</div>`;
      }
    }

    async function shareSendText(text) {
      if (!text.trim()) return;
      await shareApi('/share/text', {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ text, name: text.slice(0, 40) || 'text' }),
      });
      const box = document.getElementById('shareText');
      if (box) box.value = '';
      refreshShareList();
    }

    async function shareUploadFiles(files) {
      const label = document.getElementById('shareUploadLabel');
      const box = document.getElementById('shareUpload');
      const arr = [...files];
      try { for (let i = 0; i < arr.length; i++) {
        const f = arr[i];
        // Folders arrive as webkitRelativePath; zip the top folder client-side.
        const rel = f.webkitRelativePath || f.name;
        const topDir = rel.includes('/') ? rel.split('/')[0] : null;
        if (topDir) {
          // Group upload: zip the folder in the browser.
          label.textContent = `Zipping folder ${topDir}…`;
          box.classList.remove('hidden');
          await shareUploadFolderZipped(topDir, arr.filter((x) => (x.webkitRelativePath || x.name).startsWith(`${topDir}/`)));
          const rest = arr.filter((x) => !(x.webkitRelativePath || x.name).startsWith(`${topDir}/`));
          if (rest.length) await shareUploadFiles(rest);
          return;
        }
        label.textContent = `Uploading ${f.name} (${i + 1}/${arr.length})…`;
        box.classList.remove('hidden');
        await shareApi(`/share/file?name=${encodeURIComponent(f.name)}&mime=${encodeURIComponent(f.type || 'application/octet-stream')}`, {
          method: 'POST',
          headers: { 'content-type': 'application/octet-stream' },
          body: f,
        });
      } } finally {
        box.classList.add('hidden');
        refreshShareList();
      }
    }

    async function shareUploadFolderZipped(folderName, files) {
      if (files.length > 65535 || files.reduce((sum, file) => sum + file.size, 0) > shareLimit) throw new Error('Folder exceeds the 3 MiB Share limit.');
      // Minimal ZIP (store, no compression) built in the browser — folders go
      // over as one archive the other side can unzip.
      const enc = new TextEncoder();
      const chunks = [];
      const central = [];
      let offset = 0;
      const crcTable = (() => {
        const t = new Uint32Array(256);
        for (let n = 0; n < 256; n++) {
          let c = n;
          for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
          t[n] = c >>> 0;
        }
        return t;
      })();
      const crc32 = (buf) => {
        let c = 0xffffffff;
        for (let i = 0; i < buf.length; i++) c = crcTable[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
        return (c ^ 0xffffffff) >>> 0;
      };
      const u16 = (v) => [v & 255, (v >> 8) & 255];
      const u32 = (v) => [v & 255, (v >> 8) & 255, (v >> 16) & 255, (v >>> 24) & 255];
      const dosTime = (() => {
        const d = new Date();
        return { time: (d.getHours() << 11) | (d.getMinutes() << 5) | (d.getSeconds() >> 1), date: ((d.getFullYear() - 1980) << 9) | ((d.getMonth() + 1) << 5) | d.getDate() };
      })();

      for (const file of files) {
        const rel = (file.webkitRelativePath || file.name).slice(folderName.length + 1) || file.name;
        const data = new Uint8Array(await file.arrayBuffer());
        const nameBytes = enc.encode(rel);
        const crc = crc32(data);
        const local = new Uint8Array([
          ...u32(0x04034b50), ...u16(20), ...u16(0x800), ...u16(0), ...u16(dosTime.time), ...u16(dosTime.date),
          ...u32(crc), ...u32(data.length), ...u32(data.length), ...u16(nameBytes.length), ...u16(0), ...nameBytes,
        ]);
        chunks.push(local, data);
        central.push(new Uint8Array([
          ...u32(0x02014b50), ...u16(20), ...u16(20), ...u16(0x800), ...u16(0), ...u16(dosTime.time), ...u16(dosTime.date),
          ...u32(crc), ...u32(data.length), ...u32(data.length), ...u16(nameBytes.length), ...u16(0), ...u16(0),
          ...u16(0), ...u16(0), ...u32(0), ...u32(offset), ...nameBytes,
        ]));
        offset += local.length + data.length;
      }
      const centralSize = central.reduce((s, c) => s + c.length, 0);
      // One level of flattening only: Uint8Arrays must stay intact as elements.
      const parts = [];
      for (const part of chunks) parts.push(part);
      for (const part of central) parts.push(part);
      parts.push(new Uint8Array([
        ...u32(0x06054b50), ...u16(0), ...u16(0), ...u16(files.length), ...u16(files.length),
        ...u32(centralSize), ...u32(offset), ...u16(0),
      ]));
      const zip = new Blob(parts, { type: 'application/zip' });
      await shareApi(`/share/file?name=${encodeURIComponent(`${folderName}.zip`)}&mime=application/zip`, {
        method: 'POST',
        headers: { 'content-type': 'application/zip' },
        body: zip,
      });
    }

    function toggleShare(open = sharePanel.classList.contains('closed')) {
      if (open) {
        toggleSettings(false);
        toggleDevices(false);
        toggleDownload(false);
        toggleChangelog(false);
        toggleSecondScreen(false);
        refreshShareList();
      }
      sharePanel.classList.toggle('closed', !open);
      btnShare.classList.toggle('bg-zinc-800', open);
      btnShare.classList.toggle('text-white', open);
    }

    btnShare.addEventListener('click', (e) => {
      e.stopPropagation();
      toggleShare();
    });
    document.getElementById('btnCloseShare').addEventListener('click', () => toggleShare(false));
    document.getElementById('btnShareRefresh').addEventListener('click', () => refreshShareList());
    setInterval(() => {
      if (shareSession && !sharePanel.classList.contains('closed') && !document.hidden) refreshShareList();
    }, 10000);
    document.getElementById('btnShareSendText').addEventListener('click', () => {
      shareSendText(document.getElementById('shareText').value).catch((err) => alert(err.message));
    });
    document.getElementById('btnSharePaste').addEventListener('click', async () => {
      try {
        const text = await navigator.clipboard.readText();
        const box = document.getElementById('shareText');
        if (box) box.value = text;
      } catch {
        alert('Clipboard read blocked. Paste into the box manually (Ctrl/Cmd+V).');
      }
    });
    document.getElementById('btnSharePickFiles').addEventListener('click', () => document.getElementById('shareFileInput').click());
    document.getElementById('btnSharePickFolder').addEventListener('click', () => document.getElementById('shareFolderInput').click());
    document.getElementById('shareFileInput').addEventListener('change', (e) => shareUploadFiles(e.target.files).catch((err) => alert(err.message)));
    document.getElementById('shareFolderInput').addEventListener('change', (e) => shareUploadFiles(e.target.files).catch((err) => alert(err.message)));
    const dropZone = document.getElementById('shareDrop');
    dropZone.addEventListener('click', () => document.getElementById('shareFileInput').click());
    ['dragover', 'dragenter'].forEach((name) => dropZone.addEventListener(name, (e) => {
      e.preventDefault();
      dropZone.classList.add('border-zinc-400', 'text-zinc-300');
    }));
    ['dragleave', 'drop'].forEach((name) => dropZone.addEventListener(name, (e) => {
      e.preventDefault();
      dropZone.classList.remove('border-zinc-400', 'text-zinc-300');
    }));
    dropZone.addEventListener('drop', (e) => {
      const files = [...(e.dataTransfer?.files || [])];
      if (files.length) shareUploadFiles(files).catch((err) => alert(err.message));
    });

    btnSettings.addEventListener('click', (e) => {
      e.stopPropagation();
      toggleSettings();
    });
    btnDownloadHelper.addEventListener('click', (e) => {
      e.stopPropagation();
      toggleDownload();
    });
    btnSecondScreen.addEventListener('click', (e) => {
      e.stopPropagation();
      toggleSecondScreen();
    });
    btnChangelog.addEventListener('click', (e) => {
      e.stopPropagation();
      toggleChangelog();
    });
    document.getElementById('btnCloseSettings').addEventListener('click', () => toggleSettings(false));
    document.getElementById('btnCloseDevices').addEventListener('click', () => toggleDevices(false));
    document.getElementById('btnCloseDownload').addEventListener('click', () => toggleDownload(false));
    document.getElementById('btnCloseChangelog').addEventListener('click', () => toggleChangelog(false));
    document.getElementById('btnCloseSecondScreen').addEventListener('click', () => toggleSecondScreen(false));
    document.getElementById('btnCopySecondScreen')?.addEventListener('click', () => {
      const cmd = document.getElementById('secondScreenCmd')?.textContent || '';
      copyCommand(cmd, document.getElementById('txtCopySecondScreen'));
    });

    // Copy a command, falling back to selecting it when the clipboard API is
    // blocked (insecure origin, denied permission, embedded webview).
    async function copyCommand(cmd, label) {
      const setLabel = (text) => { if (label) label.textContent = text; };
      try {
        await navigator.clipboard.writeText(cmd);
        setLabel('Copied');
        setTimeout(() => setLabel('Copy'), 2000);
        return;
      } catch {}
      const area = document.createElement('textarea');
      area.value = cmd;
      area.setAttribute('readonly', '');
      area.style.position = 'fixed';
      area.style.opacity = '0';
      document.body.appendChild(area);
      area.select();
      let ok = false;
      try { ok = document.execCommand('copy'); } catch {}
      area.remove();
      setLabel(ok ? 'Copied' : 'Select');
      setTimeout(() => setLabel('Copy'), 2000);
    }

    const btnCopyMacCmd = document.getElementById('btnCopyMacCmd');
    const txtCopyMacCmd = document.getElementById('txtCopyMacCmd');
    if (btnCopyMacCmd) {
      btnCopyMacCmd.addEventListener('click', (e) => {
        e.stopPropagation();
        copyCommand('curl -fsSL https://webscrcpy.vercel.app/install-mac.sh | bash', txtCopyMacCmd);
      });
    }

    const btnCopyConnectCmd = document.getElementById('btnCopyConnectCmd');
    const txtCopyConnectCmd = document.getElementById('txtCopyConnectCmd');
    if (btnCopyConnectCmd) {
      btnCopyConnectCmd.addEventListener('click', (e) => {
        e.stopPropagation();
        copyCommand('curl -fsSL https://webscrcpy.vercel.app/connect-wifi.sh | bash', txtCopyConnectCmd);
      });
    }

    const btnCopyWinCmd = document.getElementById('btnCopyWinCmd');
    const txtCopyWinCmd = document.getElementById('txtCopyWinCmd');
    if (btnCopyWinCmd) {
      btnCopyWinCmd.addEventListener('click', (e) => {
        e.stopPropagation();
        copyCommand('powershell -ExecutionPolicy Bypass -c "irm https://webscrcpy.vercel.app/install-windows.ps1 | iex"', txtCopyWinCmd);
      });
    }

    const btnCopyWinConnectCmd = document.getElementById('btnCopyWinConnectCmd');
    const txtCopyWinConnectCmd = document.getElementById('txtCopyWinConnectCmd');
    if (btnCopyWinConnectCmd) {
      btnCopyWinConnectCmd.addEventListener('click', (e) => {
        e.stopPropagation();
        copyCommand('powershell -ExecutionPolicy Bypass -c "irm https://webscrcpy.vercel.app/connect-wifi.ps1 | iex"', txtCopyWinConnectCmd);
      });
    }

    // Platform tabs: show one OS at a time instead of stacking four boxes.
    function selectPlatform(os) {
      const isMac = os === 'mac';
      const tabMac = document.getElementById('tabMac');
      const tabWin = document.getElementById('tabWin');
      const paneMac = document.getElementById('paneMac');
      const paneWin = document.getElementById('paneWin');
      if (!tabMac || !tabWin || !paneMac || !paneWin) return;
      const on = 'flex-1 px-3 py-1.5 rounded-full bg-zinc-800 text-zinc-100 font-medium transition flex items-center justify-center gap-1.5';
      const off = 'flex-1 px-3 py-1.5 rounded-full text-zinc-400 hover:text-zinc-100 transition flex items-center justify-center gap-1.5';
      tabMac.className = isMac ? on : off;
      tabWin.className = isMac ? off : on;
      tabMac.setAttribute('aria-selected', String(isMac));
      tabWin.setAttribute('aria-selected', String(!isMac));
      paneMac.classList.toggle('hidden', !isMac);
      paneWin.classList.toggle('hidden', isMac);
    }

    // Pick the tab matching the visitor's OS the first time the panel opens.
    let platformChosen = false;
    function guessPlatform() {
      if (platformChosen) return;
      platformChosen = true;
      const ua = navigator.userAgent || '';
      selectPlatform(/Win/i.test(ua) ? 'win' : 'mac');
    }

    document.getElementById('tabMac')?.addEventListener('click', (e) => {
      e.stopPropagation();
      platformChosen = true;
      selectPlatform('mac');
    });
    document.getElementById('tabWin')?.addEventListener('click', (e) => {
      e.stopPropagation();
      platformChosen = true;
      selectPlatform('win');
    });

    document.addEventListener('pointerdown', (e) => {
      if (!settingsPanel.contains(e.target) && !btnSettings.contains(e.target)) toggleSettings(false);
      if (!devicePanel.contains(e.target) && !btnWebUsbConnect.contains(e.target)) toggleDevices(false);
      if (!downloadPanel.contains(e.target) && !btnDownloadHelper.contains(e.target)) toggleDownload(false);
      if (!changelogPanel.contains(e.target) && !btnChangelog.contains(e.target)) toggleChangelog(false);
    });
    function layoutCanvas() {
      const canvas = videoCanvas;
      const isFs = document.fullscreenElement != null;
      const restore = () => {
        canvas.style.position = '';
        canvas.style.left = '';
        canvas.style.top = '';
        canvas.style.transform = '';
        canvas.style.zIndex = '';
        canvas.style.width = 'auto';
        canvas.style.height = isFs ? '100vh' : 'auto';
        canvas.style.maxWidth = '100%';
        canvas.style.maxHeight = isFs ? '100vh' : 'calc(100vh - 6.5rem)';
        canvas.style.borderRadius = isFs ? '0' : (state.displayMode === 'dex' ? '12px' : '22px');
        canvas.style.boxShadow = isFs ? 'none' : '';
      };
      if (!fitScreen || !canvas.width || canvas.classList.contains('hidden')) {
        if (!fitScreen) restore();
        return;
      }
      const maxW = window.innerWidth;
      const maxH = window.innerHeight;
      const aspect = canvas.width / canvas.height;
      let width = maxW;
      let height = width / aspect;
      if (height > maxH) {
        height = maxH;
        width = height * aspect;
      }
      canvas.style.setProperty('max-width', 'none', 'important');
      canvas.style.setProperty('max-height', 'none', 'important');
      canvas.style.position = 'fixed';
      canvas.style.left = '50%';
      canvas.style.top = '50%';
      canvas.style.transform = 'translate(-50%, -50%)';
      canvas.style.zIndex = '10';
      canvas.style.width = `${Math.ceil(width)}px`;
      canvas.style.height = `${Math.ceil(height)}px`;
      canvas.style.borderRadius = '0';
      canvas.style.boxShadow = 'none';
    }

    function renderFitButton() {
      const btn = document.getElementById('btnFit');
      btn.classList.toggle('bg-white', fitScreen);
      btn.classList.toggle('text-zinc-900', fitScreen);
      btn.classList.toggle('hover:bg-zinc-200', fitScreen);
      btn.classList.toggle('hover:text-zinc-900', fitScreen);
      btn.classList.toggle('border-transparent', fitScreen);
      btn.title = fitScreen ? 'Actual size' : 'Fit to screen';
    }

    function syncScreenTools() {
      const hidden = videoCanvas.classList.contains('hidden');
      document.getElementById('screenTools').classList.toggle('hidden', hidden);
      document.body.classList.toggle('mirroring', !hidden);
      // Only clear the reveal state when mirroring stops — not on every relayout,
      // otherwise resizing would slam the toolbar shut mid-hover.
      if (hidden) document.body.classList.remove('tools-visible');
    }

    document.getElementById('btnFit').addEventListener('click', () => {
      fitScreen = !fitScreen;
      renderFitButton();
      layoutCanvas();
    });
    document.getElementById('btnZoomIn')?.addEventListener('click', () => performPinchZoom(true));
    document.getElementById('btnZoomOut')?.addEventListener('click', () => performPinchZoom(false));

    // Click on the mirrored screen toggles the side tools (auto-hide).
    videoCanvas?.addEventListener('click', () => {
      if (document.body.classList.contains('mirroring')) {
        document.body.classList.toggle('tools-visible');
      }
    });
    // Hide tools again when clicking elsewhere.
    document.addEventListener('click', (e) => {
      if (!document.body.classList.contains('mirroring')) return;
      if (e.target.closest('#screenTools') || e.target === videoCanvas) return;
      document.body.classList.remove('tools-visible');
    });

    // Auto-hide tools a moment after the pointer leaves them (fullscreen safety net).
    let toolsHideTimer = null;
    document.getElementById('screenTools')?.addEventListener('mouseleave', () => {
      clearTimeout(toolsHideTimer);
      toolsHideTimer = setTimeout(() => document.body.classList.remove('tools-visible'), 1200);
    });
    document.getElementById('screenTools')?.addEventListener('mouseenter', () => clearTimeout(toolsHideTimer));

    // Reveal header / tools when the pointer nears the screen edges (hover can't
    // reach them while they are pointer-events:none). Debounced: the canvas emits
    // pointermove continuously while the pointer moves.
    let toolsRevealPending = false;
    document.addEventListener('pointermove', (e) => {
      if (!document.body.classList.contains('mirroring')) return;
      const nearTop = e.clientY <= 56;
      const nearLeft = e.clientX <= 90;
      const anyHover = e.target.closest?.('#screenTools, header');
      if (nearTop || nearLeft || anyHover) {
        clearTimeout(toolsHideTimer);
        toolsRevealPending = false;
        document.body.classList.add('tools-visible');
      } else if (!toolsRevealPending) {
        // Schedule the hide only once per pointer excursion.
        toolsRevealPending = true;
        clearTimeout(toolsHideTimer);
        toolsHideTimer = setTimeout(() => {
          toolsRevealPending = false;
          document.body.classList.remove('tools-visible');
        }, 1200);
      }
    });

    // A focused button keeps :focus-within true forever, which pinned the header
    // open after clicking Fullscreen. Only treat focus as "show" for keyboard users,
    // and drop the class as soon as focus moves back into the page.
    document.addEventListener('keydown', (e) => {
      if (e.key === 'Tab') document.body.classList.add('using-keyboard');
    });
    document.addEventListener('pointerdown', () => document.body.classList.remove('using-keyboard'));
    document.addEventListener('focusin', (e) => {
      if (!document.body.classList.contains('using-keyboard') && e.target?.closest?.('header')) {
        e.target.blur();
      }
    });

    videoCanvas?.addEventListener('dblclick', () => {
      if (document.fullscreenElement) {
        document.exitFullscreen().catch(() => {});
      } else {
        document.documentElement.requestFullscreen().catch(() => {});
      }
    });

    async function takeScreenshot() {
      const canvas = videoCanvas;
      if (!canvas || !canvas.width || canvas.classList.contains('hidden')) {
        logTerm('Connect a phone first to take a screenshot.', 'warn');
        return;
      }
      try {
        canvas.style.transition = 'filter 0.15s ease';
        canvas.style.filter = 'brightness(2.2)';
        setTimeout(() => { canvas.style.filter = ''; }, 150);

        canvas.toBlob(async (blob) => {
          if (!blob) return;
          let pcCopied = false;
          try {
            const item = new ClipboardItem({ 'image/png': blob });
            await navigator.clipboard.write([item]);
            pcCopied = true;
          } catch (err) {
            console.warn('Computer clipboard write failed:', err);
          }

          let phoneCopied = false;
          try {
            if (state.client?.controller) {
              await state.client.controller.setClipboard({
                content: `[Screenshot: ${canvas.width}x${canvas.height} · ${new Date().toLocaleTimeString()}]`,
                paste: false
              });
              phoneCopied = true;
            }
          } catch (err) {
            console.warn('Phone clipboard set failed:', err);
          }

          if (pcCopied) {
            logTerm(`Screenshot (${canvas.width}x${canvas.height}) copied to computer clipboard.`, 'success');
          } else {
            logTerm('Screenshot captured. Please allow clipboard permission in browser.', 'warn');
          }
          if (phoneCopied) {
            logTerm('Phone clipboard updated.', 'system');
          }
        }, 'image/png');
      } catch (err) {
        logTerm(`Screenshot failed: ${err?.message ?? err}`, 'error');
      }
    }
    document.getElementById('btnScreenshot')?.addEventListener('click', takeScreenshot);

    bindHoldKey(document.getElementById('btnVolUp'), 24);
    bindHoldKey(document.getElementById('btnVolDown'), 25);
    window.addEventListener('resize', layoutCanvas);

    function renderFullscreenBtn() {
      const on = document.fullscreenElement != null;
      document.body.classList.toggle('is-fullscreen', on);
      btnFullscreen.title = on ? 'Exit fullscreen' : 'Fullscreen';
      btnFullscreen.classList.toggle('bg-zinc-800', on);
      btnFullscreen.classList.toggle('text-white', on);
      btnFullscreen.querySelector('i').className = on ? 'fa-solid fa-compress text-sm' : 'fa-solid fa-expand text-sm';
    }
    btnFullscreen.addEventListener('click', () => {
      if (document.fullscreenElement) document.exitFullscreen();
      else document.documentElement.requestFullscreen().catch(() => {});
    });
    document.addEventListener('fullscreenchange', () => {
      renderFullscreenBtn();
      layoutCanvas();
      // Reset tool visibility state when entering/leaving fullscreen.
      document.body.classList.remove('tools-visible');
    });

    document.addEventListener('keydown', (e) => {
      if (onPipMinimizeHotkey(e)) return;
      if (e.key === 'Escape' && e.target !== videoCanvas) {
        toggleSettings(false);
        toggleDevices(false);
        toggleDownload(false);
        toggleChangelog(false);
      }
    }, true);

    function updateConnectionStatus() {
      if (state.adb) {
        statusDot.className = 'w-2 h-2 rounded-full bg-emerald-400 shrink-0';
        txtDeviceName.classList.replace('text-zinc-400', 'text-zinc-200');
        btnWebUsbConnect.innerHTML = '<span>Disconnect</span>';
        btnWebUsbConnect.className = 'h-8 px-3.5 rounded-full border border-zinc-700/80 text-zinc-300 hover:bg-zinc-800 hover:text-white text-xs font-medium transition flex items-center gap-1.5';
      } else {
        statusDot.className = state.connecting
          ? 'w-2 h-2 rounded-full bg-amber-400 animate-pulse shrink-0'
          : 'w-2 h-2 rounded-full bg-zinc-600 shrink-0';
        txtDeviceName.classList.replace('text-zinc-200', 'text-zinc-400');
        btnWebUsbConnect.innerHTML = state.connecting
          ? '<i class="fa-solid fa-spinner fa-spin text-[10px]"></i><span>Connecting</span>'
          : '<i class="fa-brands fa-usb text-[11px]"></i><span>Connect</span>';
        btnWebUsbConnect.className = 'h-8 px-3.5 rounded-full bg-zinc-100 text-zinc-900 hover:bg-white disabled:opacity-50 text-xs font-medium transition flex items-center gap-1.5 shadow-sm';
      }
      btnWebUsbConnect.disabled = state.connecting;
      renderWifiStatus();
      updateRemoteStatus();
    }

    function loadWifiPhones() {
      const saved = [];
      try {
        const list = JSON.parse(localStorage.getItem('webscrcpy-phones') || 'null');
        if (Array.isArray(list)) saved.push(...list);
      } catch {}
      try {
        const old = JSON.parse(localStorage.getItem('webscrcpy-wifi') || 'null');
        if (old?.host) saved.push({ serial: old.host, name: 'Phone', host: old.host, port: 5555 });
      } catch {}
      const phones = [];
      for (const phone of saved) {
        if (!phone?.host || !isLan(phone.host)) continue;
        if (phones.some((item) => item.serial === phone.serial || item.host === phone.host)) continue;
        phones.push({
          serial: String(phone.serial || phone.host),
          name: String(phone.name || 'Phone'),
          host: phone.host,
          port: Number(phone.port) > 0 ? Number(phone.port) : 5555,
        });
      }
      state.wifiPhones = phones;
    }
    loadWifiPhones();

    function renderWifiStatus() {
      const list = document.getElementById('wifiList');
      if (!list) return;
      list.replaceChildren();
      if (state.wifiError) {
        const note = document.createElement('div');
        note.className = 'p-2.5 text-[11px] text-zinc-300 leading-relaxed bg-zinc-950 border border-zinc-800 rounded-xl space-y-1.5';
        const msg = document.createElement('p');
        msg.textContent = state.wifiError;
        note.appendChild(msg);

        if (/Wi-Fi bridge/i.test(state.wifiError)) {
          const actionBtn = document.createElement('button');
          actionBtn.type = 'button';
          actionBtn.className = 'w-full py-1.5 px-2.5 rounded-lg bg-zinc-800 hover:bg-zinc-700 text-zinc-200 text-[10px] font-medium transition flex items-center justify-center gap-1.5 border border-zinc-700/60';
          actionBtn.innerHTML = '<i class="fa-solid fa-terminal text-[9px]"></i> View Wi-Fi Setup';
          actionBtn.addEventListener('click', (e) => {
            e.stopPropagation();
            toggleDownload(true);
          });
          note.appendChild(actionBtn);
        }
        list.appendChild(note);
      }
      if (state.discoverError) {
        const note = document.createElement('div');
        note.className = 'px-2 py-2.5 text-[11px] space-y-2 rounded-xl bg-zinc-950/60 border border-amber-900/60';
        const head = document.createElement('div');
        head.className = 'flex items-center gap-2 text-amber-400 font-medium';
        head.innerHTML = '<i class="fa-solid fa-triangle-exclamation text-[10px]"></i><span>Nearby scan unavailable</span>';
        const desc = document.createElement('p');
        desc.className = 'text-zinc-500 text-[10px] leading-relaxed';
        desc.textContent = 'The Wi-Fi Helper is not reachable on this computer. Start it, then reopen this panel.';
        const btnHelper = document.createElement('button');
        btnHelper.type = 'button';
        btnHelper.className = 'w-full py-1.5 px-3 rounded-lg bg-zinc-800 hover:bg-zinc-700 text-zinc-200 text-[11px] font-medium transition flex items-center justify-center gap-1.5 border border-zinc-700/60';
        btnHelper.innerHTML = '<i class="fa-solid fa-terminal text-[10px]"></i> Wi-Fi Setup';
        btnHelper.addEventListener('click', (e) => {
          e.stopPropagation();
          toggleDownload(true);
        });
        note.append(head, desc, btnHelper);
        list.appendChild(note);
      }
      // Phones announcing themselves over mDNS. A saved entry with a stale IP
      // must not hide the live row: match only on identical host:port.
      const known = new Set(
        state.wifiPhones.map((p) => `${p.host}:${p.port || 5555}`)
      );
      const fresh = state.discovered.filter((d) =>
        !known.has(`${d.host}:${d.port}`));
      if (fresh.length) {
        const head = document.createElement('div');
        head.className = 'flex items-center gap-2 px-1 pt-1 text-[10px] text-zinc-500';
        head.innerHTML = '<i class="fa-solid fa-tower-broadcast text-emerald-500 text-[9px]"></i><span>Nearby — tap to connect</span>';
        list.appendChild(head);
        for (const device of fresh) list.appendChild(discoveredRow(device));
      }
      if (!state.wifiPhones.length && !fresh.length && !state.discoverError) {
        const empty = document.createElement('div');
        empty.className = 'px-2 py-2.5 text-[11px] space-y-2 rounded-xl bg-zinc-950/60 border border-zinc-800/80';

        const header = document.createElement('div');
        header.className = 'flex items-center gap-2 text-zinc-300 font-medium';
        header.innerHTML = '<i class="fa-solid fa-wifi text-zinc-400 text-xs"></i><span>First time using Wi-Fi?</span>';

        const desc = document.createElement('p');
        desc.className = 'text-zinc-500 text-[10px] leading-relaxed';
        desc.textContent = 'Connect your phone with a USB cable once, or setup the Wi-Fi Helper for wireless mirroring.';

        const btnHelper = document.createElement('button');
        btnHelper.type = 'button';
        btnHelper.className = 'w-full py-1.5 px-3 rounded-lg bg-zinc-800 hover:bg-zinc-700 text-zinc-200 text-[11px] font-medium transition flex items-center justify-center gap-1.5 border border-zinc-700/60';
        btnHelper.innerHTML = '<i class="fa-solid fa-terminal text-[10px]"></i> Setup Wi-Fi Helper';
        btnHelper.addEventListener('click', (e) => {
          e.stopPropagation();
          toggleDownload(true);
        });

        empty.append(header, desc, btnHelper);
        list.appendChild(empty);
        return;
      }
      const names = new Map();
      for (const phone of state.wifiPhones) names.set(phone.name, (names.get(phone.name) || 0) + 1);
      for (const phone of state.wifiPhones) list.appendChild(wifiRow(phone, names.get(phone.name) > 1));
    }

    function removeWifiPhone(phone) {
      state.wifiPhones = state.wifiPhones.filter((item) => item.serial !== phone.serial && item.host !== phone.host);
      localStorage.setItem('webscrcpy-phones', JSON.stringify(state.wifiPhones));
      if (state.wifiSerial === phone.serial && !state.adb) {
        state.wifiHost = null;
        state.wifiSerial = null;
      }
      logTerm(`Removed ${phone.name} (${phone.host}) from Wi-Fi list.`, 'system');
      renderWifiStatus();
    }

    // A phone found over mDNS that is not saved yet. One tap connects and saves.
    function discoveredRow(device) {
      const row = document.createElement('div');
      row.className = 'w-full rounded-xl hover:bg-zinc-800 transition';
      const button = document.createElement('button');
      button.type = 'button';
      button.disabled = state.connecting;
      button.className = 'w-full text-left px-3 py-2.5 rounded-xl disabled:opacity-40 transition flex items-center gap-3 min-w-0';
      const icon = document.createElement('i');
      icon.className = 'fa-solid fa-wifi text-sm w-4 text-center shrink-0 text-emerald-400';
      const text = document.createElement('span');
      text.className = 'min-w-0 flex-1';
      const name = document.createElement('span');
      name.className = 'block text-xs text-zinc-200 truncate';
      name.textContent = device.name || 'Phone';
      const detail = document.createElement('span');
      detail.className = 'block text-[10px] font-mono text-zinc-500 truncate';
      detail.textContent = `${device.host}:${device.port}${device.model ? ` · ${device.model}` : ''}`;
      text.append(name, detail);
      button.append(icon, text);
      button.addEventListener('click', (e) => {
        e.stopPropagation();
        const phone = {
          serial: device.serial || `${device.host}:${device.port}`,
          name: device.name || 'Phone',
          host: device.host,
          port: device.port,
        };
        useWifi(phone).catch((err) => {
          console.error(err);
          logTerm(`Wi-Fi error: ${err?.message ?? err}`, 'error');
        });
      });
      row.appendChild(button);
      return row;
    }

    // Populate the "Nearby" list. Silent: this runs on open and after failures.
    async function refreshDiscovered(force = true) {
      try {
        const devices = await discoverDevices(force);
        state.discovered = devices;
        state.discoverError = '';
        healSavedPhones(devices);
        renderWifiStatus();
        return devices;
      } catch {
        state.discovered = [];
        state.discoverError = 'unreachable';
        renderWifiStatus();
        return [];
      }
    }

    // A saved phone's IP goes stale after every DHCP change or reboot, which
    // made it look like a dead entry AND suppressed the Nearby row for the
    // same phone. mDNS knows the current address — write it back.
    function healSavedPhones(devices) {
      if (!devices.length) return;
      let changed = false;
      for (const phone of state.wifiPhones) {
        const match = devices.find((d) =>
          (phone.serial && d.serial && phone.serial === d.serial)
          || (phone.name && d.name && phone.name === d.name)
          || (phone.model && d.model && phone.model === d.model)
          // Old entries were saved as "samsung SM-S928B" etc.; the model
          // substring is the stable part of those names.
          || (d.model && phone.name && phone.name.includes(d.model))
          || (d.name && phone.serial === `${d.host}:${d.port}`));
        if (match && (phone.host !== match.host || phone.port !== match.port)) {
          phone.host = match.host;
          phone.port = match.port;
          if (match.serial) phone.serial = match.serial;
          if (match.name && (/^Phone \(/.test(phone.name) || /samsung|SM-/i.test(phone.name))) {
            phone.name = match.name;
          }
          changed = true;
        }
      }
      if (changed) {
        localStorage.setItem('webscrcpy-phones', JSON.stringify(state.wifiPhones));
      }
    }

    function wifiRow(phone, duplicateName) {
      const active = !!state.adb && state.wifiSerial === phone.serial;
      const row = document.createElement('div');
      row.className = 'group flex items-center justify-between w-full rounded-xl hover:bg-zinc-800 transition pr-2';

      const button = document.createElement('button');
      button.type = 'button';
      button.disabled = state.connecting;
      button.className = 'flex-1 text-left px-3 py-2.5 rounded-xl disabled:opacity-40 transition flex items-center gap-3 min-w-0';
      const icon = document.createElement('i');
      icon.className = `fa-solid fa-wifi text-sm w-4 text-center shrink-0 ${active ? 'text-emerald-400' : 'text-zinc-500'}`;
      const text = document.createElement('span');
      text.className = 'min-w-0 flex-1';
      const name = document.createElement('span');
      name.className = 'block text-xs text-zinc-200 truncate';
      name.textContent = duplicateName ? `${phone.name} · ${phone.serial.slice(-4)}` : phone.name;
      const detail = document.createElement('span');
      detail.className = 'block text-[10px] font-mono text-zinc-500 truncate';
      detail.textContent = active && state.link === 'wifi'
        ? `${phone.host} · connected`
        : active && state.link === 'usb'
          ? `${phone.host} · switch to Wi-Fi`
          : phone.host;
      text.append(name, detail);
      button.append(icon, text);
      button.addEventListener('click', (e) => {
        e.stopPropagation();
        useWifi(phone).catch((err) => {
          console.error(err);
          logTerm(`Wi-Fi error: ${err?.message ?? err}`, 'error');
        });
      });

      const delBtn = document.createElement('button');
      delBtn.type = 'button';
      delBtn.title = `Delete ${phone.name}`;
      delBtn.className = 'w-7 h-7 rounded-lg text-zinc-500 hover:text-rose-400 hover:bg-zinc-700/60 transition flex items-center justify-center opacity-0 group-hover:opacity-100 focus:opacity-100 shrink-0';
      delBtn.innerHTML = '<i class="fa-solid fa-trash-can text-xs"></i>';
      delBtn.addEventListener('click', (e) => {
        e.stopPropagation();
        removeWifiPhone(phone);
      });

      row.append(button, delBtn);
      return row;
    }

    function webUsbReady() {
      if (!browserReady()) return false;
      if (!AdbDaemonWebUsbDeviceManager.BROWSER) {
        logTerm('This browser does not support WebUSB. Please use Google Chrome or Microsoft Edge.', 'error');
        return false;
      }
      return true;
    }

    async function forgetUsbDevice(device) {
      try {
        if (typeof device.raw?.forget === 'function') {
          await device.raw.forget();
        }
      } catch (err) {
        console.warn('Could not forget USB device:', err);
      }
      logTerm(`Removed ${device.name || 'device'} (${device.serial || 'USB'}) from paired devices.`, 'system');
      await refreshDeviceList();
    }

    function deviceRow(device) {
      const row = document.createElement('div');
      row.className = 'group flex items-center justify-between w-full rounded-xl hover:bg-zinc-800 transition pr-2';

      const button = document.createElement('button');
      button.type = 'button';
      button.className = 'flex-1 text-left px-3 py-2.5 rounded-xl transition flex items-center gap-3 min-w-0';
      const icon = document.createElement('i');
      icon.className = 'fa-solid fa-mobile-screen text-zinc-500 text-sm w-4 text-center shrink-0';
      const text = document.createElement('span');
      text.className = 'min-w-0 flex-1';
      const name = document.createElement('span');
      name.className = 'block text-xs text-zinc-200 truncate';
      name.textContent = device.name || 'Android device';
      const serial = document.createElement('span');
      serial.className = 'block text-[10px] font-mono text-zinc-500 truncate';
      serial.textContent = device.serial || 'USB';
      text.append(name, serial);
      button.append(icon, text);
      button.addEventListener('click', () => connectDevice(device));

      const delBtn = document.createElement('button');
      delBtn.type = 'button';
      delBtn.title = `Forget ${device.name || 'device'}`;
      delBtn.className = 'w-7 h-7 rounded-lg text-zinc-500 hover:text-rose-400 hover:bg-zinc-700/60 transition flex items-center justify-center opacity-0 group-hover:opacity-100 focus:opacity-100 shrink-0';
      delBtn.innerHTML = '<i class="fa-solid fa-trash-can text-xs"></i>';
      delBtn.addEventListener('click', async (e) => {
        e.stopPropagation();
        await forgetUsbDevice(device);
      });

      row.append(button, delBtn);
      return row;
    }

    async function refreshDeviceList() {
      const manager = AdbDaemonWebUsbDeviceManager.BROWSER;
      deviceList.replaceChildren();
      let devices = [];
      try {
        devices = manager ? await manager.getDevices() : [];
      } catch (err) {
        logTerm(`Could not list devices: ${err?.message ?? err}`, 'error');
      }
      if (!devices.length) {
        const empty = document.createElement('p');
        empty.className = 'px-2 py-3 text-[11px] text-zinc-500 leading-relaxed';
        empty.textContent = 'No paired phone yet. Plug it in, then use Pair a new phone.';
        deviceList.appendChild(empty);
        return;
      }
      devices.forEach((device) => deviceList.appendChild(deviceRow(device)));
    }

    btnWebUsbConnect.addEventListener('click', (e) => {
      e.stopPropagation();
      if (state.adb) disconnect();
      else if (state.connecting) return;
      else toggleDevices();
    });

    document.getElementById('btnUsbConnect').addEventListener('click', async () => {
      if (!webUsbReady() || state.connecting) return;
      try {
        const device = await AdbDaemonWebUsbDeviceManager.BROWSER.requestDevice();
        if (!device) return;
        await connectDevice(device);
      } catch (err) {
        if (err?.name === 'NotFoundError') return;
        console.error(err);
        logTerm(`Error: ${err?.message ?? err}`, 'error');
      }
    });

    document.getElementById('btnPairDevice').addEventListener('click', async () => {
      const form = document.getElementById('formPair');
      form.classList.toggle('hidden');
      if (form.classList.contains('hidden')) return;
      const addrInput = document.getElementById('inputPairAddr');
      addrInput?.focus();
      // Android advertises a separate pairing port. If the bridge can see it,
      // fill the address in so the user only has to type the 6-digit code.
      const status = document.getElementById('pairStatus');
      try {
        const devices = await discoverDevices(true);
        // The pairing service only exists while "Pair device with pairing code"
        // is open on the phone, so only prefill from that — a connect port
        // would just make pairing fail.
        const pairing = devices.find((d) => d.kind === 'pairing');
        status.classList.remove('hidden');
        if (pairing) {
          if (!addrInput.value.trim()) {
            addrInput.value = `${pairing.host}:${pairing.port}`;
            addrInput.dataset.auto = '1';
            document.getElementById('inputPairCode')?.focus();
          }
          status.textContent = `Found ${pairing.name || 'phone'} — enter the 6-digit code shown on it.`;
        } else if (devices.length) {
          status.textContent = `Open "Pair device with pairing code" on ${devices[0].name || 'the phone'} and its address will fill in automatically.`;
        }
        // Keep watching briefly: the pairing service appears only once the
        // dialog is open, so poll a few times and fill it in when it shows up.
        if (!pairing) {
          for (let i = 0; i < 6; i++) {
            await new Promise((r) => setTimeout(r, 2000));
            if (document.getElementById('formPair').classList.contains('hidden')) return;
            if (addrInput.value.trim()) return;
            try {
              const again = await discoverDevices(true);
              const found = again.find((d) => d.kind === 'pairing');
              if (found) {
                addrInput.value = `${found.host}:${found.port}`;
                addrInput.dataset.auto = '1';
                document.getElementById('inputPairCode')?.focus();
                status.textContent = `Found ${found.name || 'phone'} — enter the 6-digit code shown on it.`;
                return;
              }
            } catch {}
          }
        }
      } catch {}
    });

    document.getElementById('formPair').addEventListener('submit', async (e) => {
      e.preventDefault();
      const addr = document.getElementById('inputPairAddr').value.trim();
      const code = document.getElementById('inputPairCode').value.trim();
      const status = document.getElementById('pairStatus');
      status.classList.remove('hidden');

      const match = addr.match(/^([^:]+):(\d{1,5})$/);
      if (!match) {
        status.textContent = 'Enter the pairing address as ip:port, e.g. 192.168.1.10:37123.';
        return;
      }
      if (!/^\d{6}$/.test(code)) {
        status.textContent = 'The pairing code is the 6-digit number shown on the phone.';
        return;
      }

      const [, host, port] = match;
      status.textContent = 'Pairing…';
      try {
        const res = await fetch(`${bridgeBase()}/pair?host=${encodeURIComponent(host)}&port=${port}&code=${encodeURIComponent(code)}`, { cache: 'no-store' });
        const data = await res.json();
        status.textContent = data.message || (data.ok ? 'Paired.' : 'Pairing failed.');
        if (data.ok) {
          logTerm(`Paired with ${host}. Finding the ADB port…`, 'success');
          // Pairing rotates the connect port — discover it and connect in one go.
          state.discovered = [];
          if (await connectWifiAuto(host)) {
            status.textContent = 'Paired and connected.';
            document.getElementById('formPair').classList.add('hidden');
          } else {
            await refreshDiscovered(true);
          }
        } else {
          logTerm(`Pairing failed: ${data.message || data.output || 'unknown error'}`, 'warn');
        }
      } catch (err) {
        status.textContent = 'Could not reach the Wi-Fi bridge. Run the helper in Terminal first.';
        logTerm(`Pairing error: ${err?.message ?? err}`, 'error');
      }
    });

    async function connectDevice(device) {
      if (!webUsbReady() || state.connecting) return;
      toggleDevices(false);

      state.connecting = true;
      updateConnectionStatus();
      try {
        logTerm(`Connecting to ${device.name} (${device.serial})...`, 'system');

        state.usbDevice = device;
        let connection;
        try {
          connection = await device.connect();
        } catch (err) {
          if (!(err instanceof AdbDaemonWebUsbDevice.DeviceBusyError)) throw err;
          logTerm('USB interface is busy. Disconnect other browser tabs or quit native scrcpy first. If adb is running, stop it with "adb kill-server" when you are done with any adb sessions, then retry.', 'error');
          return;
        }

        await startAdbSession(connection, device.serial, 'usb');
      } catch (err) {
        console.error(err);
        logTerm(`Error: ${err?.message ?? err}`, 'error');
        await disconnect();
      } finally {
        if (!state.adb) state.usbDevice = null;
        state.connecting = false;
        updateConnectionStatus();
      }
    }

    async function useWifi(phone) {
      if (!phone?.host || state.connecting) return;
      const onThisPhone = !!state.adb && state.wifiSerial === phone.serial;
      if (onThisPhone && state.link === 'wifi') return;
      const switching = !!state.adb && state.link === 'usb' && (state.wifiSerial === phone.serial || state.wifiHost === phone.host);
      if (switching) {
        const host = await rememberWifiAddress(state.adb, phone.serial, phone.name) || phone.host;
        phone = { ...phone, host };
        logTerm(`Switching ADB to ${host}:5555. Cable can be unplugged after this.`, 'system');
        state.wifiHandoff = true;
        try {
          await state.adb.tcpip.setPort(5555);
        } catch (err) {
          const message = String(err?.message ?? err);
          if (!/restarting in TCP mode/i.test(message)) {
            logTerm(`ADB restarting in Wi-Fi mode (${message}).`, 'system');
          }
        }
        await disconnect(true);
        state.wifiHandoff = false;
        await connectWifi(phone, 8);
        return;
      }
      if (state.adb) await disconnect(true);
      // The saved IP may be stale (DHCP moved the phone). Ask mDNS for the
      // phone's current address before giving up on the saved one.
      const current = await resolveCurrentAddress(phone);
      if (current && (current.host !== phone.host || current.port !== phone.port)) {
        logTerm(`${phone.name} moved to ${current.host}:${current.port}. Updating.`, 'system');
        phone = { ...phone, host: current.host, port: current.port };
        saveWifiPhone(phone);
      }
      if (await connectWifi(phone, 1, true)) return;
      // An auth timeout means the phone is asleep or the prompt was dismissed —
      // rescanning ports cannot fix that, so surface it instead of waiting again.
      if (/did not authorize/i.test(state.wifiError || '')) {
        logTerm(state.wifiError, 'warn');
        return;
      }
      // Saved port may be stale (Wireless Debugging ports rotate) — auto-find it.
      if (await connectWifiAuto(phone.host)) return;
      const host = await enableWifiOverCable(phone);
      if (host) await connectWifi({ ...phone, host }, 8);
      else await connectWifi(phone, 1);
    }

    async function enableWifiOverCable(phone) {
      const manager = AdbDaemonWebUsbDeviceManager.BROWSER;
      if (!manager) return null;
      let device;
      try {
        device = (await manager.getDevices()).find((item) => item.serial === phone.serial);
      } catch {}
      if (!device) return null;
      state.connecting = true;
      updateConnectionStatus();
      let adb;
      try {
        logTerm(`${phone.name} is connected via cable. Enabling Wi-Fi debugging...`, 'system');
        const connection = await device.connect();
        const transport = await AdbDaemonTransport.authenticate({ serial: device.serial, connection, credentialStore });
        adb = new Adb(transport);
        const host = await rememberWifiAddress(adb, phone.serial, phone.name) || phone.host;
        try {
          await adb.tcpip.setPort(5555);
        } catch (err) {
          if (!/restarting in TCP mode/i.test(String(err?.message ?? err))) console.warn(err);
        }
        return host;
      } catch (err) {
        if (err instanceof AdbDaemonWebUsbDevice.DeviceBusyError) {
          logTerm('Cable is in use by adb on Mac. Run "adb kill-server", then try again.', 'warn');
        } else {
          logTerm(`Could not enable Wi-Fi over cable: ${err?.message ?? err}`, 'warn');
        }
        return null;
      } finally {
        try { await adb?.close(); } catch {}
        state.connecting = false;
        updateConnectionStatus();
      }
    }

    async function connectWifi(phone, attempts = 1, probe = false) {
      const host = phone?.host;
      const port = Number(phone?.port) > 0 ? Number(phone.port) : 5555;
      if (!browserReady() || state.connecting || state.adb) return false;
      if (!host || !isLan(host)) {
        logTerm('No Wi-Fi address found for this phone yet. Connect with a cable first.', 'warn');
        return false;
      }
      toggleDevices(false);
      state.wifiError = '';
      state.wifiHost = host;
      state.wifiSerial = phone.serial;
      state.connecting = true;
      updateConnectionStatus();
      let socket;
      try {
        logTerm(`Connecting to ${phone.name} (${host})...`, 'system');
        let lastError = null;
        for (let attempt = 0; attempt < attempts; attempt++) {
          try {
            socket = await openWifiSocket(host, port);
            lastError = null;
            break;
          } catch (err) {
            lastError = err;
            const message = String(err?.message ?? err);
            if (attempt + 1 < attempts && /ECONNREFUSED|timed out|EHOSTUNREACH|ENETUNREACH|ECONNRESET/i.test(message)) {
              logTerm(`Waiting for ${phone.name} at ${host}...`, 'system');
              await new Promise((resolve) => setTimeout(resolve, 800));
              continue;
            }
            throw err;
          }
        }
        if (lastError) throw lastError;
        const connection = createAdbConnection(socket.readable, socket.writable, () => socket.close());
        await startAdbSession(connection, `${host}:${port}`, 'wifi');
        return true;
      } catch (err) {
        try { socket?.close(); } catch {}
        const message = String(err?.message ?? err);
        const unreachable = /ECONNREFUSED|timed out|EHOSTUNREACH|ENETUNREACH/i.test(message);
        const authTimeout = /did not authorize/i.test(message);
        await disconnect(true);
        if (probe && (unreachable || authTimeout)) {
          state.wifiError = authTimeout
            ? message
            : `${host}:${port} did not answer.`;
          return false;
        }
        console.error(err);
        if (authTimeout) {
          state.wifiError = message;
          logTerm(`Wi-Fi error: ${message}`, 'warn');
        } else if (unreachable) {
          const diag = await diagnoseHost(host, port);
          state.wifiError = diag;
          logTerm(`Wi-Fi error: ${diag}`, 'warn');
          if (/refused|not listening/i.test(diag)) {
            logTerm('Fix: enable Wireless debugging on the phone (Developer options), or plug in USB and run "adb tcpip 5555".', 'system');
          }
        } else {
          state.wifiError = message;
          logTerm(`Wi-Fi error: ${message}`, 'warn');
        }
        if (/Wi-Fi bridge/i.test(message)) {
          logTerm('Wi-Fi Bridge Helper is required for wireless connection.', 'warn');
          logTerm('Mac: Run "curl -fsSL https://webscrcpy.vercel.app/install-mac.sh | bash" in Terminal.', 'system');
          logTerm('Windows: Run \'powershell -ExecutionPolicy Bypass -c "irm https://webscrcpy.vercel.app/install-windows.ps1 | iex"\' in Terminal or CMD.', 'system');
          if (!state.quiet) toggleDownload(true);
        } else if (!state.quiet) {
          toggleDevices(true);
        }
        return false;
      } finally {
        state.connecting = false;
        updateConnectionStatus();
      }
    }

    function bridgeBase() {
      if (servedByBridge) return location.origin;
      return location.protocol === 'https:' ? 'https://127.0.0.1:8766' : 'http://127.0.0.1:8765';
    }

    async function findPorts(host) {
      const res = await fetch(`${bridgeBase()}/discover?host=${encodeURIComponent(host)}`, { cache: 'no-store' });
      if (!res.ok) throw new Error('discovery failed');
      const data = await res.json();
      return Array.isArray(data.ports) ? data.ports : [];
    }

    // Ask the bridge which phones it can see over mDNS. This is the whole point:
    // the phone announces its own name and IP, so the user never has to read an
    // address off the screen.
    async function discoverDevices(force = false) {
      const res = await fetch(`${bridgeBase()}/devices${force ? '?refresh=1' : ''}`, { cache: 'no-store' });
      if (!res.ok) throw new Error('discovery failed');
      const data = await res.json();
      return Array.isArray(data.devices) ? data.devices : [];
    }

    // A saved phone may have moved to a new IP. Match it by serial (stable) and
    // return the current address, so "Connect" keeps working across DHCP changes.
    async function resolveCurrentAddress(phone) {
      let devices;
      try { devices = await discoverDevices(true); } catch { return null; }
      const match = devices.find((d) =>
        (phone.serial && d.serial && d.serial === phone.serial)
        || (phone.name && d.name && d.name === phone.name));
      return match ? { host: match.host, port: match.port, name: match.name } : null;
    }

    async function connectWifiAuto(host) {
      logTerm(`Searching for ADB port on ${host}…`, 'system');
      const ports = await findPorts(host);
      if (!ports.length) {
        logTerm(`No ADB port found on ${host}. Enable Wireless debugging on the phone, or check the IP.`, 'warn');
        return false;
      }
      logTerm(`Found port(s): ${ports.join(', ')}`, 'system');
      for (const port of ports) {
        const phone = { serial: `${host}:${port}`, name: `Phone (${host}:${port})`, host, port };
        if (await connectWifi(phone, 1, true)) {
          saveWifiPhone(phone);
          return true;
        }
      }
      logTerm('Found open ports but ADB handshake failed. Re-pair or re-approve on the phone.', 'warn');
      return false;
    }

    async function diagnoseHost(host, port) {
      const base = location.protocol === 'https:' ? 'https://127.0.0.1:8766' : 'http://127.0.0.1:8765';
      try {
        const res = await fetch(`${base}/probe?host=${encodeURIComponent(host)}&port=${port}`, { cache: 'no-store' });
        if (!res.ok) throw new Error('probe failed');
        const r = await res.json();
        if (r.ok) return `${host}:${port} accepts connections but ADB handshake was rejected. The phone may need to be re-approved.`;
        if (r.reason === 'refused') return `Nothing is listening at ${host}:${port}. The phone is not running ADB over Wi-Fi (enable Wireless debugging, or run "adb tcpip 5555" over USB once).`;
        if (r.reason === 'timeout') return `${host}:${port} does not respond. The phone may be asleep, on another network, or the port is wrong.`;
        if (r.reason === 'unreachable') return `${host} is not reachable from this computer. Check that both are on the same network / VPN.`;
        return `${host}:${port} failed (${r.code || r.reason}).`;
      } catch {
        return `${host}:${port} did not answer. Ensure the Wi-Fi bridge is running, then verify the phone is listening on port ${port}.`;
      }
    }

    function browserReady() {
      if (window.self !== window.top) {
        logTerm('This page is blocked inside an iframe. Please open directly in a browser tab.', 'error');
        return false;
      }
      if (!WebCodecsVideoDecoder.isSupported) {
        logTerm('This browser does not support WebCodecs video decoding.', 'error');
        return false;
      }
      return true;
    }

    async function openWifiSocket(host, port) {
      if (typeof TCPSocket === 'function') {
        try {
          return await openDirectSocket(host, port);
        } catch (err) {
          console.warn('Direct socket failed', err);
        }
      }
      const urls = location.protocol === 'https:'
        ? ['wss://127.0.0.1:8766', 'ws://127.0.0.1:8765']
        : ['ws://127.0.0.1:8765'];
      let lastError = null;
      for (const url of urls) {
        try {
          return await openBridgeSocket(host, port, url);
        } catch (err) {
          lastError = err;
        }
      }
      throw lastError;
    }

    async function openDirectSocket(host, port) {
      const socket = new TCPSocket({ remoteAddress: host, remotePort: port });
      const opened = await socket.opened;
      return {
        readable: opened.readable,
        writable: opened.writable,
        close() { socket.close?.(); },
      };
    }

    function openBridgeSocket(host, port, url) {
      const bridgeMissing = location.protocol === 'https:'
        ? 'Wi-Fi bridge is unreachable. Ensure the Wi-Fi Helper is running on your computer. If using HTTPS/Vercel, open https://127.0.0.1:8766 in a new tab once and click "Advanced -> Proceed" to allow the local certificate.'
        : 'Wi-Fi bridge is not running. Please launch the Wi-Fi Helper or run "node wifi-bridge.mjs".';
      return new Promise((resolve, reject) => {
        let settled = false;
        const ws = new WebSocket(url);
        ws.binaryType = 'arraybuffer';
        const queue = [];
        let waiter = null;
        let closed = false;
        const fail = (err) => {
          if (settled) return;
          settled = true;
          reject(err);
          try { ws.close(); } catch {}
        };
        const readable = new ReadableStream({
          async pull(controller) {
            if (queue.length) {
              controller.enqueue(queue.shift());
              return;
            }
            if (closed) {
              controller.close();
              return;
            }
            const chunk = await new Promise((done) => { waiter = done; });
            if (!chunk) controller.close();
            else controller.enqueue(chunk);
          },
        });
        const writable = new WritableStream({
          write(chunk) {
            if (ws.readyState === WebSocket.OPEN) ws.send(chunk);
          },
          close() { ws.close(); },
        });
        ws.addEventListener('open', () => {
          ws.send(JSON.stringify({ host, port }));
        });
        ws.addEventListener('message', (event) => {
          if (typeof event.data === 'string') {
            let msg;
            try { msg = JSON.parse(event.data); } catch { return; }
            if (msg.type === 'ok' && !settled) {
              settled = true;
              resolve({ readable, writable, close() { ws.close(); } });
            } else if (msg.type === 'error') {
              fail(new Error(msg.message || 'Wi-Fi connection failed.'));
            }
            return;
          }
          const bytes = new Uint8Array(event.data);
          if (waiter) {
            const done = waiter;
            waiter = null;
            done(bytes);
          } else queue.push(bytes);
        });
        ws.addEventListener('close', () => {
          closed = true;
          if (waiter) {
            const done = waiter;
            waiter = null;
            done(null);
          }
          if (!settled) fail(new Error(bridgeMissing));
        });
        ws.addEventListener('error', () => {
          if (!settled) fail(new Error(bridgeMissing));
        });
      });
    }

    function createAdbConnection(byteReadable, byteWritable, closeSocket) {
      const reader = byteReadable.getReader();
      let buffer = new Uint8Array(0);
      const append = (chunk) => {
        if (!buffer.length) {
          buffer = chunk;
          return;
        }
        const next = new Uint8Array(buffer.length + chunk.length);
        next.set(buffer);
        next.set(chunk, buffer.length);
        buffer = next;
      };
      const readExactly = async (size) => {
        while (buffer.length < size) {
          const { done, value } = await reader.read();
          if (done || !value?.length) return null;
          append(value);
        }
        const out = buffer.subarray(0, size);
        buffer = buffer.subarray(size);
        return out;
      };
      const readable = new ReadableStream({
        async pull(controller) {
          const header = await readExactly(24);
          if (!header) {
            controller.close();
            return;
          }
          const view = new DataView(header.buffer, header.byteOffset, header.byteLength);
          const packet = {
            command: view.getUint32(0, true),
            arg0: view.getUint32(4, true),
            arg1: view.getUint32(8, true),
            payloadLength: view.getUint32(12, true),
            checksum: view.getUint32(16, true),
            magic: view.getUint32(20, true),
            payload: new Uint8Array(0),
          };
          if (packet.payloadLength) {
            const payload = await readExactly(packet.payloadLength);
            if (!payload || payload.length !== packet.payloadLength) {
              controller.close();
              return;
            }
            packet.payload = payload;
          }
          controller.enqueue(packet);
        },
      });
      const byteWriter = byteWritable.getWriter();
      const writable = new WritableStream({
        async write(chunk) {
          const send = async (packet) => {
            const payload = packet.payload ?? new Uint8Array(0);
            const header = new Uint8Array(24);
            const view = new DataView(header.buffer);
            view.setUint32(0, packet.command >>> 0, true);
            view.setUint32(4, (packet.arg0 ?? 0) >>> 0, true);
            view.setUint32(8, (packet.arg1 ?? 0) >>> 0, true);
            view.setUint32(12, payload.byteLength, true);
            view.setUint32(16, (packet.checksum ?? 0) >>> 0, true);
            view.setUint32(20, (packet.magic ?? 0) >>> 0, true);
            await byteWriter.write(header);
            if (payload.byteLength) await byteWriter.write(payload);
          };
          if (chunk && typeof chunk.tryConsume === 'function') await chunk.tryConsume(send);
          else await send(chunk);
        },
        async close() {
          try { await byteWriter.close(); } catch {}
        },
      });
      return {
        readable,
        writable,
        close() {
          try { reader.cancel(); } catch {}
          try { closeSocket?.(); } catch {}
        },
      };
    }

    async function startAdbSession(connection, serial, link) {
        logTerm(
          link === 'wifi'
            ? 'Waiting for the phone to authorize this computer. Check the phone screen for an "Allow" prompt...'
            : 'If prompted, tap "Allow" on the USB debugging prompt on your phone...',
          'warn',
        );
        // authenticate() never settles if the phone is silent — cap it so the UI can recover.
        const transport = await withTimeout(
          AdbDaemonTransport.authenticate({
            serial,
            connection,
            credentialStore,
          }),
          AUTH_TIMEOUT_MS,
          new Error(`The phone did not authorize this computer within ${Math.round(AUTH_TIMEOUT_MS / 1000)}s. Unlock the phone and tap "Allow" on the debugging prompt, then try again.`),
        );
        const adb = new Adb(transport);
        state.adb = adb;
        state.link = link;
        if (link === 'usb') state.wifiSerial = serial;
        adb.disconnected.then(() => {
          if (state.wifiHandoff || state.adb !== adb) return;
          logTerm('Device disconnected.', 'warn');
          disconnect();
        });

        const [manufacturer, model, release] = await Promise.all([
          adb.getProp('ro.product.manufacturer'),
          adb.getProp('ro.product.model'),
          adb.getProp('ro.build.version.release'),
        ]);
        if (state.adb !== adb) return;
        txtDeviceName.textContent = `${manufacturer.trim()} ${model.trim()} (Android ${release.trim()})`;
        logTerm(`Connected: ${txtDeviceName.textContent}`, 'success');
        if (link === 'usb') await rememberWifiAddress(adb, serial, `${manufacturer.trim()} ${model.trim()}`);
        if (state.adb !== adb) return;
        state.connecting = false;
        updateConnectionStatus();

        // Turn off persistent touch/pointer indicator on the physical phone
        adb.subprocess.noneProtocol.spawnWait(['settings', 'put', 'system', 'show_touches', '0']).catch(() => {});
        adb.subprocess.noneProtocol.spawnWait(['settings', 'put', 'system', 'pointer_location', '0']).catch(() => {});

        idleView.classList.add('hidden');
        idleView.style.display = 'none';

        state.hasDex = await detectDex(adb, manufacturer.trim());
        if (state.adb !== adb) return;
        renderDisplayMode();
        if (state.hasDex) {
          state.displayMode = null;
          logTerm('Samsung DeX detected. Choose Mirror or DeX.', 'system');
          showModeChooser(true);
        } else {
          state.displayMode = 'mirror';
          await startMirror();
        }
    }

    async function detectDex(adb, manufacturer) {
      state.oneUi = 0;
      let identity = manufacturer;
      if (!/samsung/i.test(identity)) {
        try {
          const [brand, model] = await Promise.all([
            adb.getProp('ro.product.brand'),
            adb.getProp('ro.product.model'),
          ]);
          identity = `${brand} ${model}`;
        } catch {}
      }
      if (!/samsung/i.test(`${manufacturer} ${identity}`)) return false;
      try {
        const oneUi = Number(await adb.getProp('ro.build.version.oneui'));
        if (Number.isFinite(oneUi)) state.oneUi = oneUi;
      } catch {}
      return true;
    }

    function showModeChooser(show) {
      const chooser = document.getElementById('modeChooser');
      const hint = document.getElementById('modeChooserHint');
      chooser.classList.toggle('hidden', !show);
      chooser.style.display = show ? 'flex' : 'none';
      if (!show) return;
      idleView.classList.add('hidden');
      idleView.style.display = 'none';
      videoCanvas.classList.add('hidden');
      videoCanvas.style.display = 'none';
      syncScreenTools();
      hint.textContent = state.oneUi > 0 && state.oneUi < 80000
        ? 'DeX in this window needs One UI 8. This phone may only show an empty desktop.'
        : 'Mirror the phone screen, or open a 1920×1080 DeX desktop.';
    }

    function renderDisplayMode() {
      const row = document.getElementById('dexModeRow');
      row.classList.toggle('hidden', !state.hasDex);
      for (const [id, mode] of [['setMirror', 'mirror'], ['setDex', 'dex']]) {
        const el = document.getElementById(id);
        const on = state.displayMode === mode;
        el.className = on
          ? 'py-1.5 rounded-lg bg-zinc-800 text-white font-medium transition'
          : 'py-1.5 rounded-lg text-zinc-500 hover:text-zinc-300 transition';
      }
    }

    async function chooseDisplayMode(mode) {
      if (!state.adb) return;
      if (state.displayMode === mode && state.client) return;
      state.displayMode = mode;
      showModeChooser(false);
      renderDisplayMode();
      if (mode === 'dex' && state.oneUi > 0 && state.oneUi < 80000) {
        logTerm('DeX on virtual displays requires One UI 8. This phone might display a blank desktop.', 'warn');
      }
      try {
        if (state.client) await restartMirror();
        else await startMirror();
      } catch (err) {
        console.error(err);
        logTerm(`Error: ${err?.message ?? err}`, 'error');
        if (state.client) await stopMirror();
        else if (state.hasDex) showModeChooser(true);
      }
    }

    async function startMirror() {
      const adb = state.adb;
      if (!adb) return;
      const dex = state.displayMode === 'dex';

      logTerm('Preparing scrcpy server on device...', 'system');
      const res = await fetch(SERVER_FILE);
      if (!res.ok) throw new Error(`Failed to load ${SERVER_FILE} (HTTP ${res.status})`);
      if (state.adb !== adb) return;
      await AdbScrcpyClient.pushServer(adb, res.body);
      if (state.adb !== adb) return;

      const options = new AdbScrcpyOptionsLatest({
        audio: false,
        control: true,
        clipboardAutosync: true,
        logLevel: 'info',
        maxSize: MAX_SIZE[state.resolution],
        videoBitRate: state.bitrate * 1_000_000,
        maxFps: state.fps,
        stayAwake: chkStayAwake.checked,
        ...(dex ? { newDisplay: '1920x1080/160' } : {}),
      });

      logTerm(dex
        ? `Starting DeX (1920x1080, ${state.bitrate} Mbps, ${state.fps} FPS)...`
        : `Starting mirror session (${state.resolution}, ${state.bitrate} Mbps, ${state.fps} FPS)...`, 'system');
      const client = await AdbScrcpyClient.start(adb, DefaultServerPath, options);
      if (state.adb !== adb) {
        try { await client.close(); } catch {}
        return;
      }
      state.client = client;

      client.output
        .pipeTo(new WritableStream({ write: (line) => logTerm(`[scrcpy] ${line}`) }))
        .catch(() => {});
      client.exited.then(() => {
        if (state.client === client) {
          logTerm('Server stopped.', 'warn');
          stopMirror();
        }
      });
      watchPhoneClipboard(client);

      const videoStream = await client.videoStream;
      const canvas = resetVideoCanvas();
      const renderer = WebGLVideoFrameRenderer.isSupported
        ? new WebGLVideoFrameRenderer(canvas, true)
        : new BitmapVideoFrameRenderer(canvas);
      const decoder = new WebCodecsVideoDecoder({ codec: videoStream.metadata.codec, renderer });
      state.decoder = decoder;
      state.lastFrames = 0;
      decoder.sizeChanged(({ width, height }) => {
        badgeRes.textContent = `${width}x${height}`;
        fitPipWindow(width, height);
        layoutCanvas();
        renderMainViews();
      });
      videoStream.stream.pipeTo(decoder.writable).catch((err) => {
        if (state.decoder === decoder) logTerm(`Video stream error: ${err?.message ?? err}`, 'error');
      });

      showModeChooser(false);
      idleView.classList.add('hidden');
      idleView.style.display = 'none';
      canvas.style.borderRadius = dex ? '12px' : '22px';
      canvas.classList.remove('hidden');
      canvas.style.display = 'block';
      syncScreenTools();
      layoutCanvas();
      renderMainViews();
      canvas.focus();

      if (chkTurnOffScreen.checked) {
        await client.controller?.setScreenPowerMode(AndroidScreenPowerMode.Off);
      }
      logTerm(dex
        ? 'Samsung DeX active. Mouse and keyboard enabled.'
        : 'Mirroring active. Mouse, keyboard, and touch enabled.', 'success');
    }

    let lastPhoneClipboard = '';

    async function writeMacClipboard(text) {
      if (!text || text === lastPhoneClipboard) return;
      lastPhoneClipboard = text;
      const targets = [];
      if (pipWindow && !pipWindow.closed) targets.push(pipWindow.navigator.clipboard);
      targets.push(navigator.clipboard);
      let lastError = null;
      for (const clipboard of targets) {
        try {
          await clipboard.writeText(text);
          const preview = text.length > 60 ? `${text.slice(0, 60)}…` : text;
          logTerm(`Copied to clipboard: ${preview.replace(/\s+/g, ' ')}`, 'success');
          return;
        } catch (err) {
          lastError = err;
        }
      }
      logTerm(`Mac clipboard sync failed: ${lastError?.message ?? lastError}. Ensure the WebScrcpy tab or PiP is active.`, 'warn');
    }

    function watchPhoneClipboard(client) {
      const stream = client?.clipboard;
      if (!stream) return;
      stream.pipeTo(new WritableStream({
        write(text) {
          writeMacClipboard(String(text ?? '')).catch(() => {});
        },
      })).catch(() => {});
    }

    async function stopMirror() {
      const { client, decoder } = state;
      state.client = null;
      state.decoder = null;
      lastPhoneClipboard = '';
      if (pipWindow) pipWindow.close();
      releasePipStream();
      try { await client?.close(); } catch {}
      try { decoder?.dispose(); } catch {}
      videoCanvas.classList.add('hidden');
      syncScreenTools();
      if (!mirrorRestarting && state.adb && state.hasDex) showModeChooser(true);
      else if (!mirrorRestarting) {
        showModeChooser(false);
        renderMainViews();
      }
      badgeRes.textContent = '--';
      badgeFps.textContent = '0 FPS';
    }

    async function restartMirror() {
      if (!state.adb || !state.client) return;
      logTerm('Restarting mirror session with updated settings...', 'system');
      mirrorRestarting = true;
      try {
        await stopMirror();
        await startMirror();
      } catch (err) {
        console.error(err);
        logTerm(`Error: ${err?.message ?? err}`, 'error');
        mirrorRestarting = false;
        if (state.client) await stopMirror();
        else if (state.hasDex) showModeChooser(true);
        else idleView.classList.remove('hidden');
      } finally {
        mirrorRestarting = false;
      }
    }

    function isLan(ip) {
      const parts = ip.split('.').map(Number);
      if (parts.length !== 4 || parts.some((n) => n > 255)) return false;
      const [a, b, c, d] = parts;
      if (d === 0 || d === 255 || a === 0 || a === 127) return false;
      return a === 10 || (a === 192 && b === 168) || (a === 172 && b >= 16 && b <= 31)
        || (a === 100 && b >= 64 && b <= 127); // Tailscale / CGNAT
    }

    function lanAddress(text, wlanOnly = false) {
      if (wlanOnly) {
        const wlan = text.match(/wlan\d[\s\S]{0,400}?inet\s+((?:\d{1,3}\.){3}\d{1,3})/);
        return wlan && isLan(wlan[1]) ? wlan[1] : null;
      }
      const src = text.match(/\bsrc\s+((?:\d{1,3}\.){3}\d{1,3})/);
      if (src && isLan(src[1])) return src[1];
      const inet = text.match(/\binet\s+((?:\d{1,3}\.){3}\d{1,3})/);
      if (inet && isLan(inet[1])) return inet[1];
      const bare = text.trim();
      return isLan(bare) ? bare : null;
    }

    function saveWifiPhone(phone) {
      state.wifiHost = phone.host;
      state.wifiSerial = phone.serial;
      state.wifiPhones = [
        { ...phone, lastUsed: Date.now() },
        ...state.wifiPhones.filter((item) => item.serial !== phone.serial && item.host !== phone.host),
      ].slice(0, 8);
      localStorage.setItem('webscrcpy-phones', JSON.stringify(state.wifiPhones));
      localStorage.setItem('webscrcpy-last-phone', JSON.stringify({ host: phone.host, port: phone.port || 5555 }));
      logTerm(`Registered ${phone.name} at ${phone.host}`, 'system');
      renderWifiStatus();
      return phone.host;
    }

    // Silently try to restore the last working phone on page load.
    async function autoReconnectLast() {
      let last = null;
      try { last = JSON.parse(localStorage.getItem('webscrcpy-last-phone') || 'null'); } catch {}
      if (!last?.host || !isLan(last.host)) return;
      if (!browserReady()) return;
      // Background attempt: stay silent so a sleeping phone does not greet every
      // page load with a red banner. Manual connects still report loudly.
      state.quiet = true;
      let phone = { serial: `${last.host}:${last.port || 5555}`, name: `Phone (${last.host})`, host: last.host, port: last.port || 5555 };
      // DHCP may have moved the phone since last visit — mDNS knows the new address.
      try {
        const saved = state.wifiPhones.find((p) => p.host === last.host || p.serial === last.serial);
        const current = await resolveCurrentAddress(saved || phone);
        if (current) phone = { ...phone, host: current.host, port: current.port, name: current.name || phone.name };
      } catch {}
      logTerm(`Restoring last connection to ${phone.host}…`, 'system');
      try {
        const ok = await connectWifi(phone, 1, true);
        // An auth timeout means the phone is asleep or the prompt was dismissed:
        // scanning ports again cannot help, so leave it to the user.
        if (!ok && !/did not authorize/i.test(state.wifiError || '')) await connectWifiAuto(phone.host);
      } finally {
        state.quiet = false;
      }
    }

    async function rememberWifiAddress(adb, serial, name) {
      const attempts = [
        [['ip', '-4', 'addr'], true],
        [['ip', '-4', 'route', 'get', '1.1.1.1'], false],
        [['ip', 'route'], false],
      ];
      for (const [args, wlanOnly] of attempts) {
        try {
          const host = lanAddress(await adb.subprocess.noneProtocol.spawnWaitText(args), wlanOnly);
          if (host) return saveWifiPhone({ serial, name: name || 'Phone', host, port: 5555 });
        } catch {}
      }
      for (const key of ['dhcp.wlan0.ipaddress', 'dhcp.wlan0.ipaddr']) {
        try {
          const host = lanAddress(await adb.getProp(key));
          if (host) return saveWifiPhone({ serial, name: name || 'Phone', host, port: 5555 });
        } catch {}
      }
      logTerm('Phone has no Wi-Fi address. Ensure it is connected to the same Wi-Fi network as your computer.', 'warn');
      return null;
    }

    let disconnecting = false;
    async function disconnect(quiet = false) {
      if (disconnecting) return;
      const adb = state.adb;
      if (!adb && !state.client && !state.link && !state.usbDevice) return;
      disconnecting = true;
      state.usbDevice = null;
      state.adb = null;
      state.hasDex = false;
      state.link = null;
      state.wifiHost = null;
      state.wifiSerial = null;
      state.connecting = false;
      try {
        await stopMirror();
        try { await adb?.close(); } catch {}
      } finally {
        disconnecting = false;
      }
      txtDeviceName.textContent = 'No device connected';
      state.displayMode = 'mirror';
      state.oneUi = 0;
      renderDisplayMode();
      updateConnectionStatus();
      refreshDeviceList().catch(() => {});
      if (adb && !quiet) logTerm('Disconnected.', 'system');
    }

    function onUsbDisconnect(event) {
      if (state.wifiHandoff || !state.usbDevice) return;
      if (event.device !== state.usbDevice.raw) return;
      if (state.link !== 'usb' && !state.connecting) return;
      logTerm('USB cable unplugged. Connection closed.', 'warn');
      disconnect(true);
    }
    navigator.usb?.addEventListener('disconnect', onUsbDisconnect);

    function usbSerial(device) {
      if (device?.serialNumber) return device.serialNumber;
      const hex = (n) => Number(n).toString(16).padStart(4, '0');
      return `${hex(device.vendorId)}x${hex(device.productId)}`;
    }

    setInterval(async () => {
      if (state.wifiHandoff || state.link !== 'usb' || !state.adb || !state.usbDevice || !navigator.usb) return;
      const serial = state.usbDevice.serial;
      try {
        const devices = await navigator.usb.getDevices();
        if (state.link !== 'usb' || state.usbDevice?.serial !== serial) return;
        if (devices.some((device) => usbSerial(device) === serial)) return;
        logTerm('USB cable unplugged. Connection closed.', 'warn');
        disconnect(true);
      } catch {}
    }, 1000);

    // A fresh canvas per session avoids reusing a rendering context owned by a disposed decoder.
    function resetVideoCanvas() {
      const canvas = videoCanvas.cloneNode(false);
      canvas.classList.remove('invisible');
      canvas.classList.remove('hidden');
      canvas.style.display = 'block';
      videoCanvas.replaceWith(canvas);
      videoCanvas = canvas;
      attachInputHandlers(canvas);
      return canvas;
    }

    function surfaceSize(el) {
      return {
        width: el.videoWidth || el.width || 0,
        height: el.videoHeight || el.height || 0,
      };
    }

    function toDevicePoint(e, el) {
      const rect = el.getBoundingClientRect();
      const { width, height } = surfaceSize(el);
      let left = e.clientX - rect.left;
      let top = e.clientY - rect.top;
      let boxW = rect.width;
      let boxH = rect.height;
      if (el.tagName === 'VIDEO' && width && height) {
        boxW = rect.width;
        boxH = rect.height;
      }
      const x = (left / boxW) * width;
      const y = (top / boxH) * height;
      return {
        pointerX: Math.round(Math.min(Math.max(x, 0), width)),
        pointerY: Math.round(Math.min(Math.max(y, 0), height)),
        videoWidth: width,
        videoHeight: height,
      };
    }

    function performPinchZoom(zoomIn, pt) {
      const controller = state.client?.controller;
      const canvas = videoCanvas;
      if (!controller || !canvas) return;
      const { width, height } = surfaceSize(canvas);
      if (!width || !height) return;

      const cx = pt ? pt.pointerX : Math.round(width / 2);
      const cy = pt ? pt.pointerY : Math.round(height / 2);

      const startDist = zoomIn ? 70 : 250;
      const endDist = zoomIn ? 250 : 70;
      const steps = 4;
      const interval = 20;

      const sendPair = (dist, action) => {
        const x0 = Math.round(Math.min(Math.max(cx - dist, 0), width));
        const x1 = Math.round(Math.min(Math.max(cx + dist, 0), width));
        const y = cy;
        const pressure = action === AndroidMotionEventAction.Up ? 0 : 1;
        controller.injectTouch({
          action,
          pointerId: 0n,
          pointerX: x0,
          pointerY: y,
          videoWidth: width,
          videoHeight: height,
          pressure,
          actionButton: 0,
          buttons: 0,
        }).catch(() => {});
        controller.injectTouch({
          action,
          pointerId: 1n,
          pointerX: x1,
          pointerY: y,
          videoWidth: width,
          videoHeight: height,
          pressure,
          actionButton: 0,
          buttons: 0,
        }).catch(() => {});
      };

      sendPair(startDist, AndroidMotionEventAction.Down);
      for (let i = 1; i <= steps; i++) {
        const currDist = startDist + ((endDist - startDist) * (i / steps));
        setTimeout(() => sendPair(currDist, AndroidMotionEventAction.Move), i * interval);
      }
      setTimeout(() => sendPair(endDist, AndroidMotionEventAction.Up), (steps + 1) * interval);
    }

    function attachInputHandlers(canvas) {
      const activePointers = new Set();
      let pinchActive = false;

      const inject = (e, action) => {
        const controller = state.client?.controller;
        if (!controller || !surfaceSize(canvas).width) return;
        e.preventDefault();
        const isMouse = e.pointerType === 'mouse';
        const isHover = action === AndroidMotionEventAction.HoverMove || action === AndroidMotionEventAction.HoverEnter || action === AndroidMotionEventAction.HoverExit;
        const btn = e.buttons === 2 ? AndroidMotionEventButton.Secondary : (e.buttons ? AndroidMotionEventButton.Primary : 0);
        controller.injectTouch({
          action,
          pointerId: isMouse ? ScrcpyPointerId.Mouse : BigInt(e.pointerId),
          ...toDevicePoint(e, canvas),
          pressure: isHover || action === AndroidMotionEventAction.Up ? 0 : 1,
          actionButton: isMouse ? btn : 0,
          buttons: isMouse ? btn : 0,
        }).catch(() => {});
      };

      canvas.addEventListener('pointerenter', (e) => {
        if (e.pointerType === 'mouse') inject(e, AndroidMotionEventAction.HoverEnter);
      });
      canvas.addEventListener('pointerleave', (e) => {
        if (e.pointerType === 'mouse') inject(e, AndroidMotionEventAction.HoverExit);
      });

      canvas.addEventListener('pointerdown', (e) => {
        canvas.focus();
        canvas.setPointerCapture(e.pointerId);

        // Pinch-to-zoom simulation (Ctrl or Cmd + Click & Drag)
        if (e.ctrlKey || e.metaKey) {
          pinchActive = true;
          const { width, height } = surfaceSize(canvas);
          const p0 = toDevicePoint(e, canvas);
          const cx = Math.round(width / 2);
          const cy = Math.round(height / 2);
          const p1X = Math.round(Math.min(Math.max(2 * cx - p0.pointerX, 0), width));
          const p1Y = Math.round(Math.min(Math.max(2 * cy - p0.pointerY, 0), height));

          state.client?.controller?.injectTouch({
            action: AndroidMotionEventAction.Down,
            pointerId: 0n,
            ...p0,
            pressure: 1,
            actionButton: 0,
            buttons: 0,
          }).catch(() => {});

          state.client?.controller?.injectTouch({
            action: AndroidMotionEventAction.Down,
            pointerId: 1n,
            pointerX: p1X,
            pointerY: p1Y,
            videoWidth: width,
            videoHeight: height,
            pressure: 1,
            actionButton: 0,
            buttons: 0,
          }).catch(() => {});
          return;
        }

        activePointers.add(e.pointerId);
        inject(e, AndroidMotionEventAction.Down);
      });

      canvas.addEventListener('pointermove', (e) => {
        if (pinchActive) {
          const { width, height } = surfaceSize(canvas);
          const p0 = toDevicePoint(e, canvas);
          const cx = Math.round(width / 2);
          const cy = Math.round(height / 2);
          const p1X = Math.round(Math.min(Math.max(2 * cx - p0.pointerX, 0), width));
          const p1Y = Math.round(Math.min(Math.max(2 * cy - p0.pointerY, 0), height));

          state.client?.controller?.injectTouch({
            action: AndroidMotionEventAction.Move,
            pointerId: 0n,
            ...p0,
            pressure: 1,
            actionButton: 0,
            buttons: 0,
          }).catch(() => {});

          state.client?.controller?.injectTouch({
            action: AndroidMotionEventAction.Move,
            pointerId: 1n,
            pointerX: p1X,
            pointerY: p1Y,
            videoWidth: width,
            videoHeight: height,
            pressure: 1,
            actionButton: 0,
            buttons: 0,
          }).catch(() => {});
          return;
        }

        if (activePointers.has(e.pointerId)) {
          inject(e, AndroidMotionEventAction.Move);
        } else if (e.pointerType === 'mouse') {
          inject(e, AndroidMotionEventAction.HoverMove);
        }
      });

      const release = (e) => {
        if (pinchActive) {
          pinchActive = false;
          const { width, height } = surfaceSize(canvas);
          const p0 = toDevicePoint(e, canvas);
          const cx = Math.round(width / 2);
          const cy = Math.round(height / 2);
          const p1X = Math.round(Math.min(Math.max(2 * cx - p0.pointerX, 0), width));
          const p1Y = Math.round(Math.min(Math.max(2 * cy - p0.pointerY, 0), height));

          state.client?.controller?.injectTouch({
            action: AndroidMotionEventAction.Up,
            pointerId: 0n,
            ...p0,
            pressure: 0,
            actionButton: 0,
            buttons: 0,
          }).catch(() => {});

          state.client?.controller?.injectTouch({
            action: AndroidMotionEventAction.Up,
            pointerId: 1n,
            pointerX: p1X,
            pointerY: p1Y,
            videoWidth: width,
            videoHeight: height,
            pressure: 0,
            actionButton: 0,
            buttons: 0,
          }).catch(() => {});
          return;
        }

        if (!activePointers.delete(e.pointerId)) return;
        inject(e, AndroidMotionEventAction.Up);
      };
      canvas.addEventListener('pointerup', release);
      canvas.addEventListener('pointercancel', release);
      canvas.addEventListener('contextmenu', (e) => {
        e.preventDefault();
        sendAdbKey(4);
      });

      canvas.addEventListener('wheel', (e) => {
        const controller = state.client?.controller;
        if (!controller || !surfaceSize(canvas).width) return;
        e.preventDefault();

        // Mac trackpad pinch gesture or Ctrl/Cmd + wheel zoom in games like Clash of Clans
        if (e.ctrlKey || e.metaKey) {
          const pt = toDevicePoint(e, canvas);
          performPinchZoom(e.deltaY < 0, pt);
          return;
        }

        const clamp = (v) => Math.min(Math.max(v, -1), 1);
        controller.injectScroll({
          ...toDevicePoint(e, canvas),
          scrollX: clamp(-e.deltaX / 100),
          scrollY: clamp(-e.deltaY / 100),
          buttons: 0,
        }).catch(() => {});
      }, { passive: false });

      canvas.addEventListener('keydown', (e) => {
        const controller = state.client?.controller;
        if (!controller || e.metaKey || e.ctrlKey || e.altKey) return;
        if (KEY_MAP[e.key] !== undefined) {
          e.preventDefault();
          sendAdbKey(KEY_MAP[e.key]);
        } else if (e.key.length === 1) {
          e.preventDefault();
          controller.injectText(e.key).catch(() => {});
        }
      });
    }

    function updatePipButton() {
      const on = !!pipWindow;
      btnPip.classList.toggle('bg-zinc-800', on);
      btnPip.classList.toggle('text-white', on);
      // visibility (not display:none) keeps the canvas rendering, which the PiP capture depends on.
      videoCanvas.classList.toggle('invisible', on);
      document.getElementById('pipView').classList.toggle('hidden', !on);
    }

    document.getElementById('btnExitPip').addEventListener('click', () => pipWindow?.close());
    document.getElementById('btnIdleConnect')?.addEventListener('click', (e) => {
      e.stopPropagation();
      toggleDevices(true);
    });
    document.getElementById('btnIdleWifiHelper')?.addEventListener('click', (e) => {
      e.stopPropagation();
      toggleDownload(true);
    });

    function releasePipStream() {
      pipStream?.getTracks().forEach((track) => track.stop());
      pipStream = null;
      pipCaptureCanvas = null;
    }

    function pipStreamFor(canvas) {
      const live = pipStream?.getVideoTracks().some((track) => track.readyState === 'live');
      if (live && pipCaptureCanvas === canvas) return pipStream;
      releasePipStream();
      pipCaptureCanvas = canvas;
      pipStream = canvas.captureStream(30);
      return pipStream;
    }

    function closePip() {
      clearTimeout(pipAspectTimer);
      clearTimeout(pipDockTimer);
      pipBezelSize = null;
      pipSettledSize = null;
      pipTrimFromUs = false;
      pipDockOpen = false;
      if (pipMinimized && pipPreferredSize) pipClosedMinimized = true;
      pipWindow = null;
      pipSizeKey = '';
      pipMinimized = false;
      pipRestoreSize = null;
      updatePipButton();
    }

    function resizePipTo(width, height) {
      if (!pipWindow) return;
      try {
        const frameW = Math.max(0, pipWindow.outerWidth - pipWindow.innerWidth);
        const frameH = Math.max(0, pipWindow.outerHeight - pipWindow.innerHeight);
        pipWindow.resizeTo(width + frameW, height + frameH);
      } catch (err) {
        console.warn('PiP resize failed', err);
      }
    }

    function openPipSize() {
      return pipPreferredSize ?? pipContentSize(videoCanvas.width, videoCanvas.height);
    }

    function onPipMinimizeHotkey(e) {
      if (!pipWindow || e.repeat) return false;
      if (!(e.ctrlKey && !e.metaKey && !e.altKey && !e.shiftKey && e.code === 'KeyA')) return false;
      const tag = e.target?.tagName;
      if (tag === 'INPUT' || tag === 'TEXTAREA' || e.target?.isContentEditable) return false;
      e.preventDefault();
      e.stopPropagation();
      setPipMinimized(!pipMinimized);
      return true;
    }

    function setPipMinimized(minimized) {
      if (!pipWindow || minimized === pipMinimized) return;
      const doc = pipWindow.document;
      const video = doc.getElementById('pipVideo');
      const bar = doc.getElementById('pipMinBar');
      const minBtn = doc.getElementById('pipMinBtn');
      if (!video || !bar || !minBtn) return;
      if (minimized) {
        pipRestoreSize = { width: pipWindow.innerWidth, height: pipWindow.innerHeight };
        pipPreferredSize = { ...pipRestoreSize };
      }
      pipMinimized = minimized;
      doc.body.style.cursor = minimized ? 'pointer' : 'default';
      if (minimized) video.style.display = 'none';
      else applyPipLayout(video);
      bar.style.display = minimized ? 'flex' : 'none';
      minBtn.style.display = minimized ? 'none' : 'grid';
      minBtn.title = minimized ? 'Restore (Ctrl+A)' : 'Minimize (Ctrl+A)';
      minBtn.textContent = minimized ? '+' : '–';
      const chrome = doc.getElementById('pipChrome');
      if (chrome) chrome.style.display = minimized ? 'none' : 'flex';
      setPipChromeOpen(false);
      clearTimeout(pipDockTimer);
      if (minimized) {
        pipDockOpen = false;
        pipSizeKey = 'min';
        layoutPipDock();
        resizePipTo(PIP_DOCK_DOT.width, PIP_DOCK_DOT.height);
      } else if (pipRestoreSize) {
        pipDockOpen = false;
        pipSizeKey = `${video.videoWidth || videoCanvas.width}x${video.videoHeight || videoCanvas.height}`;
        resizePipTo(pipRestoreSize.width, pipRestoreSize.height);
      }
    }

    function setPipChromeOpen(open) {
      const doc = pipWindow?.document;
      if (!doc || pipMinimized) open = false;
      const fillBtn = doc?.getElementById('pipFillBtn');
      const bright = doc?.getElementById('pipBright');
      if (fillBtn) fillBtn.style.display = open ? 'grid' : 'none';
      if (bright) {
        bright.style.display = open ? 'block' : 'none';
        if (!open) {
          const pop = bright.querySelector('div');
          if (pop) pop.style.display = 'none';
        }
      }
    }

    function layoutPipDock() {
      const bar = pipWindow?.document.getElementById('pipMinBar');
      if (!bar) return;
      const collapsed = pipMinimized && !pipDockOpen;
      const innerW = pipWindow.innerWidth || PIP_DOCK_DOT.width;
      const shown = collapsed ? 1 : bar.children.length;
      const button = Math.max(28, Math.min(38, Math.floor((innerW - 12) / shown)));
      for (const child of bar.children) {
        const show = !collapsed || child.id === 'pipMinPlayBtn';
        child.style.display = show ? '' : 'none';
        if (!show) continue;
        child.style.width = `${button}px`;
        child.style.height = `${button}px`;
      }
      const play = bar.querySelector('#pipMinPlayBtn');
      if (play) play.title = collapsed ? 'Play / stop. Hover for controls' : 'Play / stop';
      bar.style.justifyContent = collapsed ? 'center' : 'space-evenly';
    }

    function setPipDockOpen(open) {
      if (!pipWindow || !pipMinimized) return;
      clearTimeout(pipDockTimer);
      if (open) {
        if (pipDockOpen) return;
        pipDockOpen = true;
        layoutPipDock();
        return;
      }
      pipDockTimer = setTimeout(() => {
        if (!pipWindow || !pipMinimized) return;
        if (pipWindow.document.querySelector(':hover')) return;
        pipDockOpen = false;
        layoutPipDock();
      }, 280);
    }

    function pipContentSize(width, height) {
      const shortSide = 200;
      const landscape = width >= height;
      let innerW = landscape ? Math.round(shortSide * width / height) : shortSide;
      let innerH = landscape ? shortSide : Math.round(shortSide * height / width);
      const maxW = screen.availWidth - 48;
      const maxH = screen.availHeight - 96;
      const scale = Math.min(1, maxW / innerW, maxH / innerH);
      return {
        width: Math.max(160, Math.round(innerW * scale)),
        height: Math.max(160, Math.round(innerH * scale)),
      };
    }

    function trimPipBezel() {
      if (!pipWindow || pipMinimized || pipTrimFromUs || pipFill) return;
      const video = pipWindow.document.getElementById('pipVideo');
      const videoW = video?.videoWidth || videoCanvas.width;
      const videoH = video?.videoHeight || videoCanvas.height;
      if (!videoW || !videoH) return;
      const innerW = pipWindow.innerWidth;
      const innerH = pipWindow.innerHeight;
      if (!innerW || !innerH) return;
      const settled = pipSettledSize;
      if (settled && Math.abs(innerW - settled.width) <= 2 && Math.abs(innerH - settled.height) <= 2) return;
      const aspect = videoW / videoH;
      const dw = settled ? Math.abs(innerW - settled.width) : 0;
      const dh = settled ? Math.abs(innerH - settled.height) : 0;
      const honorWidth = !settled || dw >= dh;
      const next = honorWidth
        ? { width: innerW, height: Math.max(80, Math.round(innerW / aspect)) }
        : { width: Math.max(80, Math.round(innerH * aspect)), height: innerH };
      if (Math.abs(next.width - innerW) <= 2 && Math.abs(next.height - innerH) <= 2) {
        pipSettledSize = { width: innerW, height: innerH };
        return;
      }
      if (pipBezelSize?.width === next.width && pipBezelSize?.height === next.height) return;
      pipBezelSize = next;
      pipSettledSize = next;
      pipTrimFromUs = true;
      resizePipTo(next.width, next.height);
      pipPreferredSize = { ...next };
      setTimeout(() => { pipTrimFromUs = false; }, 250);
    }

    function scheduleTrimPipBezel() {
      if (pipFill || pipTrimFromUs || pipMinimized) return;
      clearTimeout(pipAspectTimer);
      pipAspectTimer = setTimeout(trimPipBezel, 160);
    }

    function applyPipBrightness(video) {
      video.style.filter = pipBrightness === 100 ? 'none' : `brightness(${pipBrightness / 100})`;
    }

    function applyPipLayout(video) {
      if (!video) return;
      const base = 'display:block;margin:0;background:#000;cursor:pointer;outline:none;max-width:none;max-height:none;';
      if (!pipFill || !pipWindow || pipMinimized) {
        video.style.cssText = base + 'width:100vw;height:100vh;object-fit:fill;';
        applyPipBrightness(video);
        return;
      }
      const vw = video.videoWidth || videoCanvas.width;
      const vh = video.videoHeight || videoCanvas.height;
      const ww = pipWindow.innerWidth;
      const wh = pipWindow.innerHeight;
      if (!vw || !vh || !ww || !wh) {
        video.style.cssText = base + 'position:fixed;inset:0;width:100%;height:100%;object-fit:cover;';
        applyPipBrightness(video);
        return;
      }
      const scale = Math.max(ww / vw, wh / vh);
      const w = Math.ceil(vw * scale);
      const h = Math.ceil(vh * scale);
      const left = Math.round((ww - w) / 2);
      const top = Math.round((wh - h) / 2);
      video.style.cssText = `${base}position:fixed;width:${w}px;height:${h}px;left:${left}px;top:${top}px;object-fit:fill;`;
      applyPipBrightness(video);
    }

    function renderPipFillBtn() {
      const btn = pipWindow?.document.getElementById('pipFillBtn');
      if (!btn) return;
      btn.title = pipFill ? 'Fit inside window' : 'Fill display';
      btn.innerHTML = pipFill
        ? '<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polyline points="4 14 10 14 10 20"/><polyline points="20 10 14 10 14 4"/><line x1="14" y1="10" x2="21" y2="3"/><line x1="3" y1="21" x2="10" y2="14"/></svg>'
        : '<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polyline points="15 3 21 3 21 9"/><polyline points="9 21 3 21 3 15"/><line x1="21" y1="3" x2="14" y2="10"/><line x1="3" y1="21" x2="10" y2="14"/></svg>';
      btn.style.background = pipFill ? '#fff' : 'rgba(0,0,0,.55)';
      btn.style.color = pipFill ? '#18181b' : '#fff';
    }

    function fitPipWindow(width, height) {
      if (!pipWindow || pipMinimized || !width || !height) return;
      const key = `${width}x${height}`;
      if (pipSizeKey === key) return;
      resizePipTo(pipContentSize(width, height).width, pipContentSize(width, height).height);
      pipSizeKey = key;
    }

    async function pushFileToPhone(file) {
      if (!state.adb) {
        logTerm('Cannot transfer file: Phone not connected.', 'warn');
        return;
      }
      const destPath = `/sdcard/Download/${file.name}`;
      const sizeMb = (file.size / (1024 * 1024)).toFixed(1);
      logTerm(`Pushing ${file.name} (${sizeMb} MB) to ${destPath}...`, 'system');

      try {
        const sync = await state.adb.sync();
        try {
          await sync.write({
            filename: destPath,
            file: file.stream(),
            mtime: Math.floor(file.lastModified / 1000),
          });
        } finally {
          await sync.dispose();
        }
        logTerm(`Transferred: ${file.name} -> ${destPath}`, 'success');
      } catch (err) {
        console.error('File push failed:', err);
        logTerm(`File transfer failed for ${file.name}: ${err?.message ?? err}`, 'error');
      }
    }

    const dropOverlay = document.getElementById('dropOverlay');
    let windowDragCounter = 0;
    const setWindowDropOverlay = (show) => {
      if (dropOverlay) dropOverlay.classList.toggle('hidden', !show);
    };

    window.addEventListener('dragenter', (e) => {
      e.preventDefault();
      e.stopPropagation();
      windowDragCounter++;
      if (Array.from(e.dataTransfer?.types || []).includes('Files')) {
        setWindowDropOverlay(true);
      }
    });

    window.addEventListener('dragover', (e) => {
      e.preventDefault();
      e.stopPropagation();
      if (e.dataTransfer) {
        e.dataTransfer.dropEffect = 'copy';
      }
    });

    window.addEventListener('dragleave', (e) => {
      e.preventDefault();
      e.stopPropagation();
      windowDragCounter--;
      if (windowDragCounter <= 0) {
        windowDragCounter = 0;
        setWindowDropOverlay(false);
      }
    });

    window.addEventListener('drop', async (e) => {
      e.preventDefault();
      e.stopPropagation();
      windowDragCounter = 0;
      setWindowDropOverlay(false);

      const files = e.dataTransfer?.files;
      if (!files || !files.length) return;

      if (!state.adb) {
        logTerm('Cannot transfer files: Phone not connected.', 'error');
        return;
      }

      for (const file of files) {
        await pushFileToPhone(file);
      }
    });

    async function enterPip(options = {}) {
      if (pipWindow && !options.replace) {
        pipWindow.close();
        return;
      }
      if (!('documentPictureInPicture' in window)) {
        logTerm('Picture-in-Picture is only available in standard Chrome tabs.', 'error');
        return;
      }
      if (!state.client || videoCanvas.classList.contains('hidden') || !videoCanvas.width) {
        logTerm('Connect a phone first, then activate PiP.', 'warn');
        return;
      }

      if (options.replace) pipGeneration++;
      const size = options.size ?? openPipSize();
      // First open has no saved size. Force it, or Chrome reopens the last large window.
      const useRequestedSize = options.preferInitial ?? (pipClosedMinimized || !pipPreferredSize);
      pipClosedMinimized = false;
      pipMinimized = !!options.startMinimized;
      pipSizeKey = pipMinimized ? 'min' : `${videoCanvas.width}x${videoCanvas.height}`;
      const win = await documentPictureInPicture.requestWindow({
        width: size.width,
        height: size.height,
        preferInitialWindowPlacement: useRequestedSize,
      });
      pipWindow = win;
      pipSettledSize = { width: size.width, height: size.height };
      pipBezelSize = null;

      const doc = win.document;
      doc.body.style.cssText = 'margin:0;background:#000;height:100%;overflow:hidden;font-family:Inter,sans-serif;';
      const video = doc.createElement('video');
      video.id = 'pipVideo';
      video.autoplay = true;
      video.muted = true;
      video.playsInline = true;
      video.tabIndex = 0;
      applyPipLayout(video);
      const brightWrap = doc.createElement('div');
      brightWrap.id = 'pipBright';
      brightWrap.style.cssText = 'position:relative;display:none;';
      const toolsBtn = doc.createElement('button');
      toolsBtn.type = 'button';
      toolsBtn.title = 'Controls';
      toolsBtn.innerHTML = '<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="5"/><line x1="12" y1="1" x2="12" y2="3"/><line x1="12" y1="21" x2="12" y2="23"/><line x1="4.22" y1="4.22" x2="5.64" y2="5.64"/><line x1="18.36" y1="18.36" x2="19.78" y2="19.78"/><line x1="1" y1="12" x2="3" y2="12"/><line x1="21" y1="12" x2="23" y2="12"/><line x1="4.22" y1="19.78" x2="5.64" y2="18.36"/><line x1="18.36" y1="5.64" x2="19.78" y2="4.22"/></svg>';
      toolsBtn.style.cssText = 'width:28px;height:28px;border:0;border-radius:999px;background:rgba(0,0,0,.55);color:#fff;cursor:pointer;display:grid;place-items:center;';
      const pop = doc.createElement('div');
      pop.style.cssText = 'display:none;margin-top:6px;align-items:center;gap:8px;padding:6px 8px;border-radius:16px;background:rgba(24,24,27,.92);border:1px solid #3f3f46;max-width:calc(100vw - 52px);flex-wrap:wrap;';
      const brightMark = doc.createElement('span');
      brightMark.innerHTML = '<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="5"/><line x1="12" y1="1" x2="12" y2="3"/><line x1="12" y1="21" x2="12" y2="23"/><line x1="4.22" y1="4.22" x2="5.64" y2="5.64"/><line x1="18.36" y1="18.36" x2="19.78" y2="19.78"/><line x1="1" y1="12" x2="3" y2="12"/><line x1="21" y1="12" x2="23" y2="12"/><line x1="4.22" y1="19.78" x2="5.64" y2="18.36"/><line x1="18.36" y1="5.64" x2="19.78" y2="4.22"/></svg>';
      brightMark.style.cssText = 'color:#fff;display:inline-flex;align-items:center;';
      const brightSlider = doc.createElement('input');
      brightSlider.type = 'range';
      brightSlider.min = '30';
      brightSlider.max = '200';
      brightSlider.value = String(pipBrightness);
      brightSlider.title = 'PiP brightness';
      brightSlider.style.cssText = 'width:72px;accent-color:#fff;';
      const screenBtn = doc.createElement('button');
      screenBtn.id = 'pipScreenBtn';
      screenBtn.type = 'button';
      screenBtn.style.cssText = 'width:26px;height:26px;border:0;border-radius:999px;font-size:13px;line-height:1;cursor:pointer;display:grid;place-items:center;flex:none;';
      const setToolsOpen = (open) => {
        pop.style.display = open ? 'flex' : 'none';
      };
      brightWrap.addEventListener('pointerenter', () => setToolsOpen(true));
      brightWrap.addEventListener('pointerleave', () => setToolsOpen(false));
      brightWrap.addEventListener('pointerdown', (e) => e.stopPropagation());
      brightSlider.addEventListener('input', () => {
        pipBrightness = Number(brightSlider.value);
        applyPipBrightness(video);
      });
      screenBtn.addEventListener('click', (e) => {
        e.stopPropagation();
        setPhoneScreenOff(!chkTurnOffScreen.checked).catch(() => {});
      });
      const volStyle = 'width:26px;height:26px;border:0;border-radius:999px;background:transparent;color:#fff;font-size:15px;line-height:1;cursor:pointer;display:grid;place-items:center;flex:none;';
      const volDown = doc.createElement('button');
      volDown.type = 'button';
      volDown.title = 'Volume down';
      volDown.textContent = '−';
      volDown.style.cssText = volStyle;
      const volUp = doc.createElement('button');
      volUp.type = 'button';
      volUp.title = 'Volume up';
      volUp.textContent = '+';
      volUp.style.cssText = volStyle;
      bindHoldKey(volDown, 25);
      bindHoldKey(volUp, 24);
      const rotateBtn = doc.createElement('button');
      rotateBtn.id = 'pipRotateBtn';
      rotateBtn.type = 'button';
      rotateBtn.innerHTML = '<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polyline points="23 4 23 10 17 10"/><path d="M20.49 15a9 9 0 1 1-2.12-9.36L23 10"/></svg>';
      rotateBtn.style.cssText = volStyle;
      rotateBtn.title = 'Rotate screen (portrait / landscape)';
      rotateBtn.addEventListener('click', (e) => {
        e.stopPropagation();
        rotateScreen().catch((err) => {
          logTerm(`Rotation failed: ${err?.message ?? err}`, 'error');
        });
      });
      const disconnectBtn = doc.createElement('button');
      disconnectBtn.id = 'pipDisconnectBtn';
      disconnectBtn.type = 'button';
      disconnectBtn.title = 'Disconnect';
      disconnectBtn.innerHTML = '<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M18.36 6.64a9 9 0 1 1-12.73 0"/><line x1="12" y1="2" x2="12" y2="12"/></svg>';
      disconnectBtn.style.cssText = volStyle;
      disconnectBtn.addEventListener('click', (e) => {
        e.stopPropagation();
        disconnect();
      });
      pop.append(brightMark, brightSlider, screenBtn, rotateBtn, volDown, volUp, disconnectBtn);
      brightWrap.append(toolsBtn, pop);
      const minBtn = doc.createElement('button');
      minBtn.id = 'pipMinBtn';
      minBtn.type = 'button';
      minBtn.title = 'Minimize (Ctrl+A)';
      minBtn.textContent = '–';
      minBtn.style.cssText = 'width:28px;height:28px;border:0;border-radius:999px;background:rgba(0,0,0,.55);color:#fff;font-size:18px;line-height:1;cursor:pointer;display:grid;place-items:center;flex:none;';
      minBtn.addEventListener('pointerdown', (e) => e.stopPropagation());
      minBtn.addEventListener('click', (e) => {
        e.stopPropagation();
        setPipMinimized(!pipMinimized);
      });
      const fillBtn = doc.createElement('button');
      fillBtn.id = 'pipFillBtn';
      fillBtn.type = 'button';
      fillBtn.style.cssText = 'display:none;width:28px;height:28px;border:0;border-radius:999px;background:rgba(0,0,0,.55);color:#fff;font-size:16px;line-height:1;cursor:pointer;place-items:center;flex:none;';
      fillBtn.addEventListener('pointerdown', (e) => e.stopPropagation());
      fillBtn.addEventListener('click', (e) => {
        e.stopPropagation();
        pipFill = !pipFill;
        if (pipFill) clearTimeout(pipAspectTimer);
        applyPipLayout(video);
        renderPipFillBtn();
      });
      renderPipFillBtn();
      const chrome = doc.createElement('div');
      chrome.id = 'pipChrome';
      chrome.style.cssText = 'position:fixed;top:8px;left:8px;z-index:3;display:flex;align-items:flex-start;gap:6px;';
      chrome.addEventListener('pointerenter', () => setPipChromeOpen(true));
      chrome.addEventListener('pointerleave', () => setPipChromeOpen(false));
      chrome.append(minBtn, fillBtn, brightWrap);
      const bar = buildWalkmanBar(doc);
      doc.body.addEventListener('click', (e) => {
        if (!pipMinimized || e.target.closest('button')) return;
        setPipMinimized(false);
      });
      doc.body.append(video, chrome, bar);
      if (pipMinimized) {
        video.style.display = 'none';
        bar.style.display = 'flex';
        minBtn.style.display = 'none';
        chrome.style.display = 'none';
        doc.body.style.cursor = 'pointer';
        pipDockOpen = false;
        layoutPipDock();
      }

      video.srcObject = pipStreamFor(videoCanvas);
      video.addEventListener('resize', () => {
        if (pipFill) {
          applyPipLayout(video);
          return;
        }
        fitPipWindow(video.videoWidth, video.videoHeight);
      });
      await video.play();
      state.client?.controller?.resetVideo()?.catch(() => {});
      attachInputHandlers(video);
      video.focus();

      renderPipScreenBtn();
      win.addEventListener('resize', () => {
        if (pipMinimized) {
          layoutPipDock();
          return;
        }
        if (pipFill) {
          applyPipLayout(win.document.getElementById('pipVideo'));
          return;
        }
        scheduleTrimPipBezel();
      });
      win.addEventListener('keydown', onPipMinimizeHotkey, true);
      const generation = ++pipGeneration;
      win.addEventListener('pagehide', () => {
        if (generation !== pipGeneration) return;
        closePip();
      });
      doc.documentElement.addEventListener('pointerenter', () => setPipDockOpen(true));
      doc.documentElement.addEventListener('pointerleave', () => setPipDockOpen(false));

      const dropOverlay = doc.createElement('div');
      dropOverlay.id = 'pipDropOverlay';
      dropOverlay.style.cssText = 'position:fixed;inset:0;background:rgba(9,9,11,0.92);backdrop-filter:blur(6px);z-index:9999;display:none;align-items:center;justify-content:center;pointer-events:none;color:#fff;font-family:Inter,sans-serif;text-align:center;border:1px dashed rgba(255,255,255,0.28);box-sizing:border-box;';
      doc.body.append(dropOverlay);

      const iconPhoneMin = '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" style="flex:none;opacity:0.9;"><rect x="5" y="2" width="14" height="20" rx="2.5"/><path d="M12 6v8m0 0l-2.5-2.5m2.5 2.5l2.5-2.5"/><path d="M10 18h4"/></svg>';
      const iconPhoneFull = '<svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" style="opacity:0.9;margin-bottom:2px;"><rect x="5" y="2" width="14" height="20" rx="3"/><path d="M12 6v8m0 0l-3-3m3 3l3-3"/><path d="M10 18h4"/></svg>';
      const iconCheckMin = '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="#34d399" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round" style="flex:none;"><path d="M20 6L9 17l-5-5"/></svg>';
      const iconCheckFull = '<svg width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="#34d399" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" style="margin-bottom:2px;"><path d="M20 6L9 17l-5-5"/></svg>';

      let dragCounter = 0;
      let overlayResetTimer = null;
      const setDropOverlay = (show, statusText = '', isSuccess = false) => {
        clearTimeout(overlayResetTimer);
        if (!show) {
          dropOverlay.style.display = 'none';
          return;
        }
        if (pipMinimized) {
          dropOverlay.style.flexDirection = 'row';
          dropOverlay.style.gap = '8px';
          dropOverlay.style.padding = '0 10px';
          const icon = isSuccess ? iconCheckMin : iconPhoneMin;
          dropOverlay.innerHTML = statusText
            ? `${icon}<span style="font-size:11px;font-weight:600;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;max-width:180px;">${statusText}</span>`
            : `${icon}<span style="font-size:11px;font-weight:600;white-space:nowrap;">Drop file to phone</span>`;
        } else {
          dropOverlay.style.flexDirection = 'column';
          dropOverlay.style.gap = '6px';
          dropOverlay.style.padding = '12px';
          const icon = isSuccess ? iconCheckFull : iconPhoneFull;
          dropOverlay.innerHTML = statusText
            ? `${icon}<div style="font-size:12px;font-weight:600;max-width:90%;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;">${statusText}</div><div style="font-size:10px;color:#a1a1aa;font-family:monospace;">/sdcard/Download/</div>`
            : `${icon}<div style="font-size:12px;font-weight:600;">Drop file to push to phone</div><div style="font-size:10px;color:#a1a1aa;font-family:monospace;">/sdcard/Download/</div>`;
        }
        dropOverlay.style.display = 'flex';
      };

      const handleDragEnter = (e) => {
        e.preventDefault();
        e.stopPropagation();
        dragCounter++;
        if (Array.from(e.dataTransfer?.types || []).includes('Files')) {
          setDropOverlay(true);
        }
      };

      const handleDragOver = (e) => {
        e.preventDefault();
        e.stopPropagation();
        if (e.dataTransfer) {
          e.dataTransfer.dropEffect = 'copy';
        }
      };

      const handleDragLeave = (e) => {
        e.preventDefault();
        e.stopPropagation();
        dragCounter--;
        if (dragCounter <= 0 || !e.relatedTarget || !doc.contains(e.relatedTarget)) {
          dragCounter = 0;
          setDropOverlay(false);
        }
      };

      const handleDrop = async (e) => {
        e.preventDefault();
        e.stopPropagation();
        dragCounter = 0;

        const files = e.dataTransfer?.files;
        if (!files || !files.length) {
          setDropOverlay(false);
          return;
        }

        if (!state.adb) {
          logTerm('Cannot transfer files: Phone not connected.', 'error');
          setDropOverlay(true, 'Phone not connected');
          overlayResetTimer = setTimeout(() => setDropOverlay(false), 2000);
          return;
        }

        for (const file of files) {
          setDropOverlay(true, `Pushing ${file.name}...`);
          await pushFileToPhone(file);
        }
        setDropOverlay(true, `Saved ${files.length} file(s)!`, true);
        overlayResetTimer = setTimeout(() => setDropOverlay(false), 2000);
      };

      [win, doc, doc.body].forEach((target) => {
        target.addEventListener('dragenter', handleDragEnter);
        target.addEventListener('dragover', handleDragOver);
        target.addEventListener('dragleave', handleDragLeave);
        target.addEventListener('drop', handleDrop);
      });

      updatePipButton();
      if (!options.replace) {
        logTerm('Picture-in-Picture active. Ctrl+A to minimize or restore. Window stays on top.', 'success');
      }
    }

    btnPip.addEventListener('click', () => {
      enterPip().catch((err) => {
        console.error(err);
        try { pipWindow?.close(); } catch {}
        closePip();
        logTerm(`Picture-in-Picture failed: ${err?.message ?? err}`, 'error');
      });
    });

    function bindHoldKey(btn, code) {
      let timer = 0;
      const stop = () => {
        clearInterval(timer);
        timer = 0;
      };
      btn.addEventListener('pointerdown', (e) => {
        e.stopPropagation();
        e.preventDefault();
        sendAdbKey(code).catch(() => {});
        stop();
        timer = setInterval(() => sendAdbKey(code).catch(() => {}), 160);
      });
      btn.addEventListener('pointerup', stop);
      btn.addEventListener('pointercancel', stop);
      btn.addEventListener('pointerleave', stop);
      btn.addEventListener('click', (e) => e.stopPropagation());
    }

    function bindTapKey(btn, code) {
      btn.addEventListener('pointerdown', (e) => e.stopPropagation());
      btn.addEventListener('click', (e) => {
        e.stopPropagation();
        sendAdbKey(code).catch(() => {});
      });
    }

    function walkmanKey(doc, iconHtml, title) {
      const btn = doc.createElement('button');
      btn.type = 'button';
      btn.title = title;
      btn.innerHTML = iconHtml;
      btn.style.cssText = 'flex:none;width:34px;height:34px;border:0;border-radius:8px;background:#27272a;color:#f4f4f5;font-size:13px;line-height:1;cursor:pointer;display:inline-flex;align-items:center;justify-content:center;';
      return btn;
    }

    function buildWalkmanBar(doc) {
      const bar = doc.createElement('div');
      bar.id = 'pipMinBar';
      bar.style.cssText = 'display:none;box-sizing:border-box;width:100%;height:100%;align-items:center;justify-content:space-evenly;padding:0 6px;background:#09090b;';
      const iconBack = '<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polyline points="9 14 4 9 9 4"/><path d="M20 20v-7a4 4 0 0 0-4-4H4"/></svg>';
      const iconPrev = '<svg width="13" height="13" viewBox="0 0 24 24" fill="currentColor"><polygon points="19 20 9 12 19 4 19 20"/><line x1="5" y1="19" x2="5" y2="5" stroke="currentColor" stroke-width="2"/></svg>';
      const iconPlay = '<svg width="13" height="13" viewBox="0 0 24 24" fill="currentColor"><polygon points="5 3 19 12 5 21 5 3"/></svg>';
      const iconNext = '<svg width="13" height="13" viewBox="0 0 24 24" fill="currentColor"><polygon points="5 4 15 12 5 20 5 4"/><line x1="19" y1="5" x2="19" y2="19" stroke="currentColor" stroke-width="2"/></svg>';
      const iconScreen = '<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="2" y="3" width="20" height="14" rx="2"/><line x1="8" y1="21" x2="16" y2="21"/><line x1="12" y1="17" x2="12" y2="21"/></svg>';
      const iconHangup = '<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M18.36 6.64a9 9 0 1 1-12.73 0"/><line x1="12" y1="2" x2="12" y2="12"/></svg>';
      const goBack = walkmanKey(doc, iconBack, 'Back to PiP');
      const backward = walkmanKey(doc, iconPrev, 'Backward');
      const play = walkmanKey(doc, iconPlay, 'Play / stop');
      play.id = 'pipMinPlayBtn';
      const next = walkmanKey(doc, iconNext, 'Next');
      const up = walkmanKey(doc, '+', 'Volume up');
      const down = walkmanKey(doc, '−', 'Volume down');
      const screen = walkmanKey(doc, iconScreen, 'Turn off phone screen');
      screen.id = 'pipMinScreenBtn';
      const hangUp = walkmanKey(doc, iconHangup, 'Disconnect');
      hangUp.id = 'pipMinDisconnectBtn';
      goBack.addEventListener('pointerdown', (e) => e.stopPropagation());
      goBack.addEventListener('click', (e) => {
        e.stopPropagation();
        setPipMinimized(false);
      });
      screen.addEventListener('pointerdown', (e) => e.stopPropagation());
      screen.addEventListener('click', (e) => {
        e.stopPropagation();
        setPhoneScreenOff(!chkTurnOffScreen.checked).catch(() => {});
      });
      hangUp.addEventListener('pointerdown', (e) => e.stopPropagation());
      hangUp.addEventListener('click', (e) => {
        e.stopPropagation();
        disconnect();
      });
      bindTapKey(backward, 88);
      bindTapKey(play, 85);
      bindTapKey(next, 87);
      bindHoldKey(up, 24);
      bindHoldKey(down, 25);
      bar.append(goBack, backward, play, next, down, up, screen, hangUp);
      return bar;
    }

    async function sendAdbKey(code) {
      const controller = state.client?.controller;
      if (controller) {
        const base = { keyCode: code, repeat: 0, metaState: 0 };
        await controller.injectKeyCode({ ...base, action: AndroidKeyEventAction.Down });
        await controller.injectKeyCode({ ...base, action: AndroidKeyEventAction.Up });
        return;
      }
      if (state.adb) {
        try {
          await state.adb.subprocess.noneProtocol.spawnWait(['input', 'keyevent', String(code)]);
          return;
        } catch (e) {
          logTerm(`Key event failed: ${e?.message ?? e}`, 'error');
        }
        return;
      }
      logTerm('No device connected.', 'warn');
    }

    async function expandNotifications() {
      if (state.adb) {
        try {
          await state.adb.subprocess.noneProtocol.spawnWait(['cmd', 'statusbar', 'expand']);
          logTerm('Notifications expanded.', 'system');
        } catch (e) {
          await sendAdbKey(83);
        }
      } else {
        logTerm('No device connected.', 'warn');
      }
    }

    async function injectTextToPhone(text) {
      if (!text) return;
      if (state.client?.controller) {
        try {
          await state.client.controller.setClipboard({
            content: text,
            paste: true,
          });
          logTerm(`Sent text: "${text}"`, 'success');
          return;
        } catch (e) {
          console.warn('Clipboard paste failed, trying shell input text:', e);
        }
      }
      if (state.adb) {
        try {
          const escaped = text.replace(/([\\"'`$\s&;()|<>{}[\]*?~!])/g, '\\$1');
          await state.adb.subprocess.noneProtocol.spawnWaitText(['input', 'text', escaped || text]);
          logTerm(`Sent text: "${text}"`, 'success');
        } catch (e) {
          logTerm(`Text send failed: ${e?.message ?? e}`, 'error');
        }
      } else {
        logTerm('No device connected.', 'warn');
      }
    }

    function renderMainViews() {
      const isRemote = state.viewMode === 'remote';
      const remoteView = document.getElementById('remoteView');
      const videoCanvas = document.getElementById('videoCanvas');
      const idleView = document.getElementById('idleView');
      const modeChooser = document.getElementById('modeChooser');
      const pipView = document.getElementById('pipView');
      const screenTools = document.getElementById('screenTools');

      if (isRemote) {
        if (idleView) { idleView.classList.add('hidden'); idleView.style.display = 'none'; }
        if (videoCanvas) { videoCanvas.classList.add('hidden'); videoCanvas.style.display = 'none'; }
        if (modeChooser) { modeChooser.classList.add('hidden'); modeChooser.style.display = 'none'; }
        if (pipView) { pipView.classList.add('hidden'); pipView.style.display = 'none'; }
        if (screenTools) screenTools.classList.add('hidden');
        if (remoteView) { remoteView.classList.remove('hidden'); remoteView.style.display = 'flex'; }
      } else {
        document.body.classList.remove('mirroring', 'tools-visible');
        if (remoteView) { remoteView.classList.add('hidden'); remoteView.style.display = 'none'; }
        if (pipWindow) {
          if (pipView) { pipView.classList.remove('hidden'); pipView.style.display = 'flex'; }
          if (videoCanvas) { videoCanvas.classList.add('hidden'); videoCanvas.style.display = 'none'; }
          if (idleView) { idleView.classList.add('hidden'); idleView.style.display = 'none'; }
          if (modeChooser) { modeChooser.classList.add('hidden'); modeChooser.style.display = 'none'; }
          if (screenTools) screenTools.classList.add('hidden');
        } else if (state.client && videoCanvas) {
          if (videoCanvas) { videoCanvas.classList.remove('hidden'); videoCanvas.style.display = 'block'; }
          if (idleView) { idleView.classList.add('hidden'); idleView.style.display = 'none'; }
          if (modeChooser) { modeChooser.classList.add('hidden'); modeChooser.style.display = 'none'; }
          if (pipView) { pipView.classList.add('hidden'); pipView.style.display = 'none'; }
          if (screenTools) screenTools.classList.remove('hidden');
          document.body.classList.add('mirroring');
          document.body.classList.remove('tools-visible');
        } else if (state.hasDex && !state.client) {
          showModeChooser(true);
        } else {
          if (idleView) { idleView.classList.remove('hidden'); idleView.style.display = 'flex'; }
          if (videoCanvas) { videoCanvas.classList.add('hidden'); videoCanvas.style.display = 'none'; }
          if (modeChooser) { modeChooser.classList.add('hidden'); modeChooser.style.display = 'none'; }
          if (pipView) { pipView.classList.add('hidden'); pipView.style.display = 'none'; }
          if (screenTools) screenTools.classList.add('hidden');
        }
      }
    }

    function setViewMode(mode) {
      state.viewMode = mode;
      const isRemote = mode === 'remote';
      const btnMirror = document.getElementById('btnModeMirror');
      const btnRemote = document.getElementById('btnModeRemote');
      const btnToolRemote = document.getElementById('btnToolRemote');

      if (btnMirror) {
        btnMirror.className = isRemote
          ? 'px-3 py-1 rounded-full text-zinc-400 hover:text-zinc-100 transition flex items-center gap-1.5'
          : 'px-3 py-1 rounded-full bg-zinc-800 text-zinc-100 font-medium transition flex items-center gap-1.5 shadow-sm';
      }
      if (btnRemote) {
        btnRemote.className = isRemote
          ? 'px-3 py-1 rounded-full bg-zinc-800 text-zinc-100 font-medium transition flex items-center gap-1.5 shadow-sm'
          : 'px-3 py-1 rounded-full text-zinc-400 hover:text-zinc-100 transition flex items-center gap-1.5';
      }
      if (btnToolRemote) {
        btnToolRemote.classList.toggle('bg-zinc-100', isRemote);
        btnToolRemote.classList.toggle('text-zinc-900', isRemote);
        btnToolRemote.classList.toggle('text-zinc-400', !isRemote);
      }

      renderMainViews();
      updateRemoteStatus();
      logTerm(isRemote
        ? 'Switched to Remote Control Mode (Wi-Fi / USB, 0% video overhead).'
        : 'Switched to Mirroring Mode.', 'system');
    }

    function updateRemoteStatus() {
      const dot = document.getElementById('remoteStatusDot');
      const txt = document.getElementById('remoteStatusText');
      if (dot && txt) {
        if (state.adb) {
          const linkType = state.link === 'wifi' ? 'Wi-Fi' : 'USB';
          const name = state.wifiSerial || state.usbDevice?.name || txtDeviceName?.textContent || 'Connected Phone';
          dot.className = 'w-2 h-2 rounded-full bg-emerald-400 shrink-0';
          txt.textContent = `${linkType} Remote Active · ${name}`;
        } else {
          dot.className = 'w-2 h-2 rounded-full bg-zinc-600 shrink-0';
          txt.textContent = 'No Device Connected (Connect via Wi-Fi or USB)';
        }
      }
    }

    // =========================================================================
    // WebRTC Peer-to-Peer TV & Phone Remote Logic
    // =========================================================================
    let tvRemotePeer = null;
    let activeRemoteConn = null;
    let tvRemotePeerUrl = '';
    let activityTimer = null;

    function flashRemoteActivity(text) {
      const pill = document.getElementById('remoteActivityPill');
      const txt = document.getElementById('remoteActivityText');
      if (!pill || !txt) return;
      txt.textContent = text;
      pill.classList.remove('hidden');
      clearTimeout(activityTimer);
      activityTimer = setTimeout(() => {
        pill.classList.add('hidden');
      }, 1500);
    }

    function renderRemoteQr(url) {
      const qrBox = document.getElementById('remoteQrBox');
      const qrSpinner = document.getElementById('remoteQrSpinner');
      const inputUrl = document.getElementById('remotePeerUrlInput');
      tvRemotePeerUrl = url;
      if (inputUrl) inputUrl.value = url;
      if (qrBox && typeof QRCode !== 'undefined') {
        qrBox.innerHTML = '';
        new QRCode(qrBox, {
          text: url,
          width: 170,
          height: 170,
          colorDark: '#09090b',
          colorLight: '#ffffff',
          correctLevel: QRCode.CorrectLevel.M,
        });
        if (qrSpinner) qrSpinner.style.display = 'none';
      }
    }

    function buildRemoteUrl(peerId) {
      const customHost = localStorage.getItem('webscrcpy-custom-remote-host');
      if (customHost) {
        const prefix = customHost.startsWith('http://') || customHost.startsWith('https://') ? '' : 'http://';
        const url = new URL(prefix + customHost.replace(/\/$/, '') + '/remote.html');
        url.searchParams.set('peer', peerId);
        return url.toString();
      }
      const remoteUrl = new URL('./remote.html', window.location.href);
      remoteUrl.searchParams.set('peer', peerId);
      return remoteUrl.toString();
    }

    function getLocalRemoteUrl(peerId) {
      const id = peerId || currentPeerHostId || (tvRemotePeer && tvRemotePeer.id);
      const url = new URL('./remote.html', window.location.href);
      if (id) url.searchParams.set('peer', id);
      return url.toString();
    }

    let currentPeerHostId = '';

    function detectLocalIp() {
      return new Promise((resolve) => {
        let done = false;
        const finish = (ip) => {
          if (!done) {
            done = true;
            try { pc.close(); } catch {}
            resolve(ip);
          }
        };
        let pc;
        try {
          const RTCPC = window.RTCPeerConnection || window.webkitRTCPeerConnection || window.mozRTCPeerConnection;
          if (!RTCPC) return finish(null);
          pc = new RTCPC({ iceServers: [{ urls: 'stun:stun.l.google.com:19302' }] });
          pc.createDataChannel('local-ip-probe');
          pc.onicecandidate = (evt) => {
            if (!evt || !evt.candidate || !evt.candidate.candidate) return;
            const cand = evt.candidate.candidate;
            const parts = cand.split(' ');
            for (let i = 0; i < parts.length; i++) {
              const item = parts[i];
              if (/^(\d{1,3}\.){3}\d{1,3}$/.test(item)) {
                if (item !== '127.0.0.1' && !item.startsWith('0.') && !item.startsWith('169.254.')) {
                  finish(item);
                  return;
                }
              }
            }
          };
          pc.createOffer().then(o => pc.setLocalDescription(o)).catch(() => finish(null));
          setTimeout(() => finish(null), 1500);
        } catch {
          finish(null);
        }
      });
    }

    async function handleRemoteSwipe(direction) {
      const canvas = videoCanvas;
      const { width, height } = (canvas && surfaceSize(canvas).width) ? surfaceSize(canvas) : { width: 1080, height: 2340 };
      const cx = Math.round(width / 2);
      const cy = Math.round(height / 2);
      let x1 = cx, y1 = cy, x2 = cx, y2 = cy;
      if (direction === 'up') {
        y1 = Math.round(height * 0.70);
        y2 = Math.round(height * 0.30);
      } else if (direction === 'down') {
        y1 = Math.round(height * 0.30);
        y2 = Math.round(height * 0.70);
      } else if (direction === 'left') {
        x1 = Math.round(width * 0.80);
        x2 = Math.round(width * 0.20);
      } else if (direction === 'right') {
        x1 = Math.round(width * 0.20);
        x2 = Math.round(width * 0.80);
      }

      if (state.client?.controller) {
        const ctrl = state.client.controller;
        const pId = 0n;
        try {
          await ctrl.injectTouch({ action: AndroidMotionEventAction.Down, pointerId: pId, pointerX: x1, pointerY: y1, videoWidth: width, videoHeight: height, pressure: 1, actionButton: 0, buttons: 0 });
          const steps = 4;
          for (let i = 1; i <= steps; i++) {
            const curX = Math.round(x1 + (x2 - x1) * (i / steps));
            const curY = Math.round(y1 + (y2 - y1) * (i / steps));
            await ctrl.injectTouch({ action: AndroidMotionEventAction.Move, pointerId: pId, pointerX: curX, pointerY: curY, videoWidth: width, videoHeight: height, pressure: 1, actionButton: 0, buttons: 0 });
          }
          await ctrl.injectTouch({ action: AndroidMotionEventAction.Up, pointerId: pId, pointerX: x2, pointerY: y2, videoWidth: width, videoHeight: height, pressure: 0, actionButton: 0, buttons: 0 });
        } catch {}
      } else if (state.adb) {
        try {
          await state.adb.subprocess.noneProtocol.spawnWait(['input', 'swipe', String(x1), String(y1), String(x2), String(y2), '250']);
        } catch {}
      }
    }

    function handleRemoteScroll(scrollX, scrollY) {
      if (state.client?.controller) {
        const canvas = videoCanvas;
        const { width, height } = (canvas && surfaceSize(canvas).width) ? surfaceSize(canvas) : { width: 1080, height: 2340 };
        state.client.controller.injectScroll({
          pointerX: Math.round(width / 2),
          pointerY: Math.round(height / 2),
          videoWidth: width,
          videoHeight: height,
          scrollX: Math.min(Math.max(scrollX, -1), 1),
          scrollY: Math.min(Math.max(scrollY, -1), 1),
          buttons: 0,
        }).catch(() => {});
      }
    }

    function initTvRemotePeer() {
      if (tvRemotePeer) return;
      const statusText = document.getElementById('remotePeerText');
      const statusDot = document.getElementById('remotePeerDot');

      // Check if file:// or localhost is used and display the helper warning
      const isFileOrLocal = window.location.protocol === 'file:' || window.location.hostname === 'localhost' || window.location.hostname === '127.0.0.1';
      const warningBox = document.getElementById('remoteLocalWarning');
      const inputCustomHost = document.getElementById('inputCustomHost');
      if (isFileOrLocal && warningBox) {
        warningBox.classList.remove('hidden');
        if (inputCustomHost) {
          inputCustomHost.value = localStorage.getItem('webscrcpy-custom-remote-host') || '';
        }

        // Auto-detect computer LAN IP so user does not need to type manually
        detectLocalIp().then((ip) => {
          const badge = document.getElementById('remoteAutoIpBadge');
          const desc = document.getElementById('remoteLocalWarningDesc');
          if (ip) {
            const port = window.location.port || '8000';
            const autoHost = `${ip}:${port}`;
            if (badge) {
              badge.textContent = `LAN: ${ip}`;
              badge.className = 'text-[9px] font-mono px-1.5 py-0.5 rounded bg-emerald-950/60 border border-emerald-800 text-emerald-400';
            }
            if (desc) {
              desc.textContent = `Auto-detected LAN host: ${autoHost}. QR code configured for phone access.`;
            }
            if (!localStorage.getItem('webscrcpy-custom-remote-host')) {
              if (inputCustomHost) inputCustomHost.value = autoHost;
              localStorage.setItem('webscrcpy-custom-remote-host', autoHost);
              if (currentPeerHostId) {
                const targetUrl = buildRemoteUrl(currentPeerHostId);
                renderRemoteQr(targetUrl);
              }
            }
            logTerm('Auto-detected computer LAN IP: ' + autoHost, 'success');
          } else {
            if (badge) badge.textContent = 'Manual LAN IP';
          }
        });
      }

      if (typeof Peer === 'undefined') {
        if (statusText) statusText.textContent = 'PeerJS library not loaded.';
        return;
      }

      const hostId = 'webscrcpy-' + Math.random().toString(36).substring(2, 10);
      try {
        tvRemotePeer = new Peer(hostId, {
          debug: 1,
          config: {
            iceServers: [
              { urls: 'stun:stun.l.google.com:19302' },
              { urls: 'stun:stun1.l.google.com:19302' },
              { urls: 'stun:stun2.l.google.com:19302' },
            ]
          }
        });
      } catch (err) {
        console.error('Peer init error:', err);
        if (statusText) statusText.textContent = 'Failed to initialize peer.';
        return;
      }

      tvRemotePeer.on('open', (id) => {
        currentPeerHostId = id;
        const targetUrl = buildRemoteUrl(id);
        renderRemoteQr(targetUrl);
        const btnOpen = document.getElementById('btnOpenRemoteTab');
        if (btnOpen) btnOpen.href = getLocalRemoteUrl(id);

        if (statusText) statusText.textContent = 'Scan QR code with phone';
        if (statusDot) statusDot.className = 'w-1.5 h-1.5 rounded-full bg-zinc-400 animate-pulse';
      });

      tvRemotePeer.on('connection', (conn) => {
        activeRemoteConn = conn;
        if (statusText) statusText.textContent = 'Phone connected (WebRTC P2P)';
        if (statusDot) statusDot.className = 'w-1.5 h-1.5 rounded-full bg-emerald-400';
        logTerm('Phone Remote connected via WebRTC: ' + conn.peer, 'success');
        flashRemoteActivity('Phone connected');
        try { conn.send({ type: 'screen_state', off: !!chkTurnOffScreen.checked }); } catch {}

        conn.on('data', (data) => {
          if (!data) return;
          if (data.type === 'key' && typeof data.code === 'number') {
            sendAdbKey(data.code).catch(() => {});
            flashRemoteActivity('Key: ' + data.code);
          } else if (data.type === 'text' && typeof data.text === 'string') {
            injectTextToPhone(data.text).catch(() => {});
            flashRemoteActivity('Text: "' + data.text.slice(0, 15) + '"');
          } else if (data.type === 'swipe' && typeof data.direction === 'string') {
            handleRemoteSwipe(data.direction).catch(() => {});
            flashRemoteActivity('Swipe: ' + data.direction.toUpperCase());
          } else if (data.type === 'scroll') {
            handleRemoteScroll(data.scrollX || 0, data.scrollY || 0);
          } else if (data.type === 'toggle_screen' || data.type === 'screen_off') {
            const nextOff = typeof data.off === 'boolean' ? data.off : !chkTurnOffScreen.checked;
            setPhoneScreenOff(nextOff).then(() => {
              try { conn.send({ type: 'screen_state', off: chkTurnOffScreen.checked }); } catch {}
            }).catch(() => {});
            flashRemoteActivity(nextOff ? 'Phone screen off' : 'Phone screen on');
          }
        });

        conn.on('close', () => {
          if (activeRemoteConn === conn) activeRemoteConn = null;
          if (statusText) statusText.textContent = 'Phone disconnected. Waiting for scan...';
          if (statusDot) statusDot.className = 'w-1.5 h-1.5 rounded-full bg-zinc-400 animate-pulse';
          logTerm('Phone Remote WebRTC disconnected.', 'warn');
        });
      });

      tvRemotePeer.on('error', (err) => {
        console.warn('Peer error:', err);
        if (statusText) statusText.textContent = 'P2P Error: ' + (err?.type || err?.message || err);
        if (statusDot) statusDot.className = 'w-1.5 h-1.5 rounded-full bg-rose-500';
      });
    }

    function initRemoteControls() {
      document.getElementById('btnModeMirror')?.addEventListener('click', () => setViewMode('mirror'));
      document.getElementById('btnModeRemote')?.addEventListener('click', () => setViewMode('remote'));
      document.getElementById('btnToolRemote')?.addEventListener('click', () => {
        setViewMode(state.viewMode === 'remote' ? 'mirror' : 'remote');
      });

      // Auto detect LAN IP button
      document.getElementById('btnAutoDetectIp')?.addEventListener('click', async () => {
        logTerm('Probing local network IP via WebRTC...', 'system');
        const badge = document.getElementById('remoteAutoIpBadge');
        const desc = document.getElementById('remoteLocalWarningDesc');
        if (badge) badge.textContent = 'Probing...';
        const ip = await detectLocalIp();
        if (ip) {
          const port = window.location.port || '8000';
          const autoHost = `${ip}:${port}`;
          const input = document.getElementById('inputCustomHost');
          if (input) input.value = autoHost;
          localStorage.setItem('webscrcpy-custom-remote-host', autoHost);
          if (currentPeerHostId) {
            const newUrl = buildRemoteUrl(currentPeerHostId);
            renderRemoteQr(newUrl);
          }
          if (badge) {
            badge.textContent = `LAN: ${ip}`;
            badge.className = 'text-[9px] font-mono px-1.5 py-0.5 rounded bg-emerald-950/60 border border-emerald-800 text-emerald-400';
          }
          if (desc) {
            desc.textContent = `Auto-detected LAN host: ${autoHost}. QR code configured for phone access.`;
          }
          logTerm(`Auto-detected computer LAN IP: ${autoHost}`, 'success');
        } else {
          if (badge) badge.textContent = 'Manual LAN IP';
          logTerm('Could not auto-detect LAN IP. Please enter it manually.', 'warn');
        }
      });

      // Apply custom remote host URL / IP
      document.getElementById('btnApplyCustomHost')?.addEventListener('click', () => {
        const input = document.getElementById('inputCustomHost');
        const val = input ? input.value.trim() : '';
        if (val) {
          localStorage.setItem('webscrcpy-custom-remote-host', val);
        } else {
          localStorage.removeItem('webscrcpy-custom-remote-host');
        }
        if (currentPeerHostId) {
          const newUrl = buildRemoteUrl(currentPeerHostId);
          renderRemoteQr(newUrl);
          logTerm('Updated remote QR with host: ' + (val || 'default'), 'system');
        }
      });

      // Copy pairing link button
      const btnCopyRemoteUrl = document.getElementById('btnCopyRemoteUrl');
      const txtCopyRemoteUrl = document.getElementById('txtCopyRemoteUrl');
      btnCopyRemoteUrl?.addEventListener('click', async () => {
        if (!tvRemotePeerUrl) return;
        try {
          await navigator.clipboard.writeText(tvRemotePeerUrl);
          if (txtCopyRemoteUrl) txtCopyRemoteUrl.textContent = 'Copied!';
          setTimeout(() => { if (txtCopyRemoteUrl) txtCopyRemoteUrl.textContent = 'Copy'; }, 2000);
        } catch {
          prompt('Pairing URL:', tvRemotePeerUrl);
        }
      });

      // Open pairing link in new tab on this computer
      document.getElementById('btnOpenRemoteTab')?.addEventListener('click', (e) => {
        const id = currentPeerHostId || (tvRemotePeer && tvRemotePeer.id);
        if (!id) {
          e.preventDefault();
          logTerm('Remote pairing link is still initializing. Please wait a moment...', 'warn');
          return;
        }
        const localUrl = getLocalRemoteUrl(id);
        e.currentTarget.href = localUrl;
      });

      // Initialize WebRTC P2P peer so QR code is ready immediately
      initTvRemotePeer();
    }

    function markCustomProfile() {
      const txtProfile = document.getElementById('txtActiveProfile');
      if (txtProfile) txtProfile.textContent = 'Custom';
      const unselected = 'py-1.5 px-1 rounded-lg text-zinc-400 hover:text-white transition flex flex-col items-center gap-0.5';
      const btnG = document.getElementById('profGaming');
      const btnB = document.getElementById('profBalanced');
      const btnQ = document.getElementById('profQuality');
      if (btnG) btnG.className = unselected;
      if (btnB) btnB.className = unselected;
      if (btnQ) btnQ.className = unselected;
    }

    function applyQualityProfile(profile) {
      const txtProfile = document.getElementById('txtActiveProfile');
      const btnG = document.getElementById('profGaming');
      const btnB = document.getElementById('profBalanced');
      const btnQ = document.getElementById('profQuality');

      const unselected = 'py-1.5 px-1 rounded-lg text-zinc-400 hover:text-white transition flex flex-col items-center gap-0.5';
      const selected = 'py-1.5 px-1 rounded-lg bg-zinc-800 text-white font-medium transition flex flex-col items-center gap-0.5';

      let res = '1080p';
      let bitrate = 8;
      let fps = 60;
      let label = 'Balanced';

      if (profile === 'gaming') {
        res = '720p';
        bitrate = 4;
        fps = 60;
        label = 'Gaming (720p · 4M)';
      } else if (profile === 'quality') {
        res = '1080p';
        bitrate = 16;
        fps = 60;
        label = 'Quality (1080p · 16M)';
      } else {
        res = '1080p';
        bitrate = 8;
        fps = 60;
        label = 'Balanced (1080p · 8M)';
      }

      if (btnG) btnG.className = profile === 'gaming' ? selected : unselected;
      if (btnB) btnB.className = profile === 'balanced' ? selected : unselected;
      if (btnQ) btnQ.className = profile === 'quality' ? selected : unselected;
      if (txtProfile) txtProfile.textContent = label.split(' ')[0];

      state.bitrate = bitrate;
      state.fps = fps;

      const rBitrate = document.getElementById('rangeBitrate');
      const rFps = document.getElementById('rangeFps');
      if (rBitrate) rBitrate.value = String(bitrate);
      if (rFps) rFps.value = String(fps);
      document.getElementById('txtBitrate').textContent = `${bitrate} Mbps`;
      document.getElementById('txtFps').textContent = `${fps} FPS`;

      setResolution(res);
      logTerm(`Applied ${label} performance profile.`, 'system');
    }

    document.getElementById('profGaming')?.addEventListener('click', () => applyQualityProfile('gaming'));
    document.getElementById('profBalanced')?.addEventListener('click', () => applyQualityProfile('balanced'));
    document.getElementById('profQuality')?.addEventListener('click', () => applyQualityProfile('quality'));

    document.getElementById('rangeBitrate').addEventListener('input', (e) => {
      document.getElementById('txtBitrate').textContent = `${e.target.value} Mbps`;
      markCustomProfile();
    });
    document.getElementById('rangeBitrate').addEventListener('change', (e) => {
      state.bitrate = Number(e.target.value);
      restartMirror();
    });
    document.getElementById('rangeFps').addEventListener('input', (e) => {
      document.getElementById('txtFps').textContent = `${e.target.value} FPS`;
      markCustomProfile();
    });
    document.getElementById('rangeFps').addEventListener('change', (e) => {
      state.fps = Number(e.target.value);
      restartMirror();
    });
    chkStayAwake.addEventListener('change', () => restartMirror());
    async function setPhoneScreenOff(off) {
      chkTurnOffScreen.checked = off;
      renderPipScreenBtn();
      updateRemoteStatus();
      if (activeRemoteConn && activeRemoteConn.open) {
        try { activeRemoteConn.send({ type: 'screen_state', off }); } catch {}
      }
      const controller = state.client?.controller;
      if (controller) {
        await controller.setScreenPowerMode(off ? AndroidScreenPowerMode.Off : AndroidScreenPowerMode.Normal);
      } else if (state.adb) {
        if (off) {
          await state.adb.subprocess.noneProtocol.spawnWait(['settings', 'put', 'system', 'screen_brightness', '0']).catch(() => {});
        } else {
          await state.adb.subprocess.noneProtocol.spawnWait(['settings', 'put', 'system', 'screen_brightness', '128']).catch(() => {});
        }
      }
      logTerm(off ? 'Phone physical screen turned off.' : 'Phone physical screen turned on.', 'system');
    }

    function renderPipScreenBtn() {
      const off = chkTurnOffScreen.checked;
      const title = off ? 'Phone screen is off' : 'Turn off phone screen';
      const drawer = pipWindow?.document.getElementById('pipScreenBtn');
      if (drawer) {
        drawer.innerHTML = '<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="2" y="3" width="20" height="14" rx="2"/><line x1="8" y1="21" x2="16" y2="21"/><line x1="12" y1="17" x2="12" y2="21"/></svg>';
        drawer.title = title;
        drawer.style.background = off ? '#fff' : 'transparent';
        drawer.style.color = off ? '#18181b' : '#fff';
      }
      const min = pipWindow?.document.getElementById('pipMinScreenBtn');
      if (min) {
        min.title = title;
        min.style.background = off ? '#f4f4f5' : '#27272a';
        min.style.color = off ? '#18181b' : '#f4f4f5';
      }
    }

    async function rotateScreen() {
      const adb = state.adb;
      if (!adb) {
        logTerm('No device connected.', 'warn');
        return;
      }
      const landscape = videoCanvas.width > videoCanvas.height;
      const rotation = landscape ? '0' : '1';
      const shell = (args) => adb.subprocess.noneProtocol.spawnWaitText(args);
      const out = await shell(['cmd', 'window', 'user-rotation', 'lock', rotation]).catch((err) => String(err?.message ?? err));
      if (/unknown|error|exception|not found/i.test(out)) {
        await shell(['settings', 'put', 'system', 'accelerometer_rotation', '0']);
        await shell(['settings', 'put', 'system', 'user_rotation', rotation]);
      }
      logTerm(landscape
        ? 'Rotated to portrait.'
        : 'Rotated to landscape.', 'system');
    }

    chkTurnOffScreen.addEventListener('change', () => {
      setPhoneScreenOff(chkTurnOffScreen.checked).catch(() => {});
    });

    function renderResolution() {
      ['res1080', 'res720', 'res480'].forEach(id => {
        const el = document.getElementById(id);
        el.className = id === `res${state.resolution.replace('p', '')}`
          ? 'py-1.5 rounded-lg bg-zinc-800 text-white font-medium transition'
          : 'py-1.5 rounded-lg text-zinc-500 hover:text-zinc-300 transition';
      });
    }

    function setResolution(res) {
      if (state.resolution === res) return;
      state.resolution = res;
      renderResolution();
      restartMirror();
    }
    window.setResolution = setResolution;
    document.getElementById('btnChooseMirror').addEventListener('click', () => chooseDisplayMode('mirror'));
    document.getElementById('btnChooseDex').addEventListener('click', () => chooseDisplayMode('dex'));
    document.getElementById('setMirror').addEventListener('click', () => chooseDisplayMode('mirror'));
    document.getElementById('setDex').addEventListener('click', () => chooseDisplayMode('dex'));

    document.getElementById('btnClearTerm').addEventListener('click', () => {
      termOutput.innerHTML = '';
    });

    termForm.addEventListener('submit', async (e) => {
      e.preventDefault();
      let cmd = termInput.value.trim();
      if (!cmd) return;
      termInput.value = '';
      logTerm(`$ ${cmd}`);

      if (cmd === 'clear') {
        termOutput.innerHTML = '';
        return;
      }
      if (!state.adb) {
        logTerm('No device connected. Click "Connect" (USB) first.', 'warn');
        return;
      }
      cmd = cmd.replace(/^adb\s+shell\s+/, '');
      try {
        const output = await state.adb.subprocess.noneProtocol.spawnWaitText(cmd);
        logTerm(output.trimEnd() || '(no output)', 'success');
      } catch (err) {
        logTerm(`Error: ${err?.message ?? err}`, 'error');
      }
    });

    setInterval(() => {
      const decoder = state.decoder;
      if (!decoder) return;
      const frames = decoder.framesRendered;
      badgeFps.textContent = `${frames - state.lastFrames} FPS`;
      state.lastFrames = frames;
    }, 1000);

    window.addEventListener('beforeunload', () => {
      state.client?.close();
      state.adb?.close();
    });

    renderResolution();
    renderDisplayMode();
    updateConnectionStatus();
    initRemoteControls();
    logTerm(navigator.usb ? 'WebUSB is available. Ready to connect.' : 'WebUSB is not supported in this browser.', navigator.usb ? 'success' : 'error');

    const btnToggleManualIp = document.getElementById('btnToggleManualIp');
    const formManualIp = document.getElementById('formManualIp');
    const inputManualIp = document.getElementById('inputManualIp');

    if (btnToggleManualIp && formManualIp) {
      btnToggleManualIp.addEventListener('click', (e) => {
        e.stopPropagation();
        formManualIp.classList.toggle('hidden');
        if (!formManualIp.classList.contains('hidden')) inputManualIp?.focus();
      });
      formManualIp.addEventListener('submit', (e) => {
        e.preventDefault();
        const raw = inputManualIp.value.trim();
        const match = raw.match(/^([0-9.]+)(?::(\d{1,5}))?$/);
        const ip = match?.[1] || '';
        const port = match?.[2] ? Number(match[2]) : 5555;
        if (!isLan(ip) || port < 1 || port > 65535) {
          logTerm('Enter an IP or IP:port, e.g. 192.168.1.50 or 192.168.1.50:37123 (Wireless debugging ports are random).', 'warn');
          return;
        }
        const phone = { serial: `${ip}:${port}`, name: `Phone (${ip}:${port})`, host: ip, port };
        saveWifiPhone(phone);
        formManualIp.classList.add('hidden');
        inputManualIp.value = '';
        (match[2] ? useWifi(phone) : connectWifiAuto(ip)).catch((err) => {
          console.error(err);
          logTerm(`Wi-Fi error: ${err?.message ?? err}`, 'error');
        });
      });
    }

    document.getElementById('btnSyncClipboard').addEventListener('click', async () => {
      try {
        const text = await navigator.clipboard.readText();
        if (!text) {
          logTerm('Clipboard is empty.', 'warn');
          return;
        }
        if (state.client?.controller) {
          await state.client.controller.setClipboard({ content: text, paste: false });
          const preview = text.length > 50 ? `${text.slice(0, 50)}…` : text;
          logTerm(`Clipboard synced to phone: ${preview.replace(/\s+/g, ' ')}`, 'success');
        } else if (state.adb) {
          const escapedText = text.replace(/([ "$`\\])/g, '\\$1');
          await state.adb.subprocess.noneProtocol.spawnWaitText(['input', 'text', escapedText]);
          const preview = text.length > 50 ? `${text.slice(0, 50)}…` : text;
          logTerm(`Text typed to phone: ${preview.replace(/\s+/g, ' ')}`, 'success');
        } else {
          logTerm('No phone connected.', 'warn');
        }
      } catch (err) {
        console.error('Failed to read clipboard:', err);
        logTerm(`Clipboard access denied: ${err?.message ?? err}. Please allow clipboard permission in your browser.`, 'warn');
      }
    });

    // Restore the last working phone shortly after load.
    setTimeout(() => {
      if (!state.adb && !state.connecting && !state.usbDevice) autoReconnectLast().catch(() => {});
    }, 1200);
APP_JS_EOF

cat << 'TANGO_EOF' > "$INSTALL_DIR/tango-bundle.js"
var _a=Object.create;var yn=Object.defineProperty;var ga=Object.getOwnPropertyDescriptor;var xa=Object.getOwnPropertyNames;var wa=Object.getPrototypeOf,ya=Object.prototype.hasOwnProperty;var Et=(r,e)=>()=>(e||r((e={exports:{}}).exports,e),e.exports),le=(r,e)=>{for(var t in e)yn(r,t,{get:e[t],enumerable:!0})},ba=(r,e,t,i)=>{if(e&&typeof e=="object"||typeof e=="function")for(let o of xa(e))!ya.call(r,o)&&o!==t&&yn(r,o,{get:()=>e[o],enumerable:!(i=ga(e,o))||i.enumerable});return r};var xo=(r,e,t)=>(t=r!=null?_a(wa(r)):{},ba(e||!r||!r.__esModule?yn(t,"default",{value:r,enumerable:!0}):t,r));var Ks=Et((Ty,Ys)=>{var Xs={validateDimension:function(r){if(r<=0||r!==(r|0))throw"YUV plane dimensions must be a positive integer"},validateOffset:function(r){if(r<0||r!==(r|0))throw"YUV plane offsets must be a non-negative integer"},format:function(r){var e=r.width,t=r.height,i=r.chromaWidth||e,o=r.chromaHeight||t,n=r.cropLeft||0,s=r.cropTop||0,a=r.cropWidth||e-n,c=r.cropHeight||t-s,l=r.displayWidth||a,u=r.displayHeight||c;return this.validateDimension(e),this.validateDimension(t),this.validateDimension(i),this.validateDimension(o),this.validateOffset(n),this.validateOffset(s),this.validateDimension(a),this.validateDimension(c),this.validateDimension(l),this.validateDimension(u),{width:e,height:t,chromaWidth:i,chromaHeight:o,cropLeft:n,cropTop:s,cropWidth:a,cropHeight:c,displayWidth:l,displayHeight:u}},suitableStride:function(r){Xs.validateDimension(r);var e=4,t=r%e;return t==0?r:r+(e-t)},allocPlane:function(r,e,t,i,o){var n,s;if(this.validateDimension(r),this.validateDimension(e),o=o||0,i=i||this.suitableStride(r),this.validateDimension(i),i<r)throw"Invalid input stride for YUV plane; must be larger than width";if(n=i*e,t){if(t.length-o<n)throw"Invalid input buffer for YUV plane; must be large enough for stride times height";s=t.slice(o,o+n)}else s=new Uint8Array(n),i=i||this.suitableStride(r);return{bytes:s,stride:i}},lumaPlane:function(r,e,t,i){return this.allocPlane(r.width,r.height,e,t,i)},chromaPlane:function(r,e,t,i){return this.allocPlane(r.chromaWidth,r.chromaHeight,e,t,i)},frame:function(r,e,t,i){return e=e||this.lumaPlane(r),t=t||this.chromaPlane(r),i=i||this.chromaPlane(r),{format:r,y:e,u:t,v:i}},copyPlane:function(r){return{bytes:r.bytes.slice(),stride:r.stride}},copyFrame:function(r){return{format:r.format,y:this.copyPlane(r.y),u:this.copyPlane(r.u),v:this.copyPlane(r.v)}},transferables:function(r){return[r.y.bytes.buffer,r.u.bytes.buffer,r.v.bytes.buffer]}};Ys.exports=Xs});var un=Et((Cy,$s)=>{(function(){"use strict";function r(e,t){throw new Error("abstract")}r.prototype.drawFrame=function(e){throw new Error("abstract")},r.prototype.clear=function(){throw new Error("abstract")},$s.exports=r})()});var Qs=Et((Ay,Zs)=>{(function(){"use strict";function r(e){for(var t=0,i=e>>1;i!=0;)i=i>>1,t++;if(e!==1<<t)throw"chroma plane dimensions must be power of 2 ratio to luma plane dimensions; got "+e;return t}Zs.exports=r})()});var ea=Et((Py,Js)=>{(function(){"use strict";var r=Qs();function e(t,i){var o=t.format.width|0,n=t.format.height|0,s=r(t.format.width/t.format.chromaWidth)|0,a=r(t.format.height/t.format.chromaHeight)|0,c=t.y.bytes,l=t.u.bytes,u=t.v.bytes,m=t.y.stride|0,p=t.u.stride|0,d=t.v.stride|0,f=o<<2,g=0,b=0,x=0,w=0,v=0,R=0,k=0,L=0,P=0,I=0,y=0,T=0,_=0,ee=0,Y=0,G=0,be=0,K=0;if(s==1&&a==1)for(k=0,L=f,K=0,G=0;G<n;G+=2){for(b=G*m|0,x=b+m|0,w=K*p|0,v=K*d|0,Y=0;Y<o;Y+=2)P=l[w++]|0,I=u[v++]|0,T=(409*I|0)-57088|0,_=(100*P|0)+(208*I|0)-34816|0,ee=(516*P|0)-70912|0,y=298*c[b++]|0,i[k]=y+T>>8,i[k+1]=y-_>>8,i[k+2]=y+ee>>8,k+=4,y=298*c[b++]|0,i[k]=y+T>>8,i[k+1]=y-_>>8,i[k+2]=y+ee>>8,k+=4,y=298*c[x++]|0,i[L]=y+T>>8,i[L+1]=y-_>>8,i[L+2]=y+ee>>8,L+=4,y=298*c[x++]|0,i[L]=y+T>>8,i[L+1]=y-_>>8,i[L+2]=y+ee>>8,L+=4;k+=f,L+=f,K++}else for(R=0,G=0;G<n;G++)for(be=0,K=G>>a,g=G*m|0,w=K*p|0,v=K*d|0,Y=0;Y<o;Y++)be=Y>>s,P=l[w+be]|0,I=u[v+be]|0,T=(409*I|0)-57088|0,_=(100*P|0)+(208*I|0)-34816|0,ee=(516*P|0)-70912|0,y=298*c[g++]|0,i[R]=y+T>>8,i[R+1]=y-_>>8,i[R+2]=y+ee>>8,R+=4}Js.exports={convertYCbCr:e}})()});var ra=Et((Iy,ta)=>{(function(){"use strict";var r=un(),e=ea();function t(i){var o=this,n=i.getContext("2d"),s=null,a=null,c=null;function l(m,p){s=n.createImageData(m,p);for(var d=s.data,f=m*p*4,g=0;g<f;g+=4)d[g+3]=255}function u(m,p){a=document.createElement("canvas"),a.width=m,a.height=p,c=a.getContext("2d")}return o.drawFrame=function(p){var d=p.format;(i.width!==d.displayWidth||i.height!==d.displayHeight)&&(i.width=d.displayWidth,i.height=d.displayHeight),(s===null||s.width!=d.width||s.height!=d.height)&&l(d.width,d.height),e.convertYCbCr(p,s.data);var f=d.cropWidth!=d.displayWidth||d.cropHeight!=d.displayHeight,g;f?(a||u(d.cropWidth,d.cropHeight),g=c):g=n,g.putImageData(s,-d.cropLeft,-d.cropTop,d.cropLeft,d.cropTop,d.cropWidth,d.cropHeight),f&&n.drawImage(a,0,0,d.displayWidth,d.displayHeight)},o.clear=function(){n.clearRect(0,0,i.width,i.height)},o}t.prototype=Object.create(r.prototype),ta.exports=t})()});var na=Et((Ry,ia)=>{ia.exports={vertex:`precision mediump float;

attribute vec2 aPosition;
attribute vec2 aLumaPosition;
attribute vec2 aChromaPosition;
varying vec2 vLumaPosition;
varying vec2 vChromaPosition;
void main() {
    gl_Position = vec4(aPosition, 0, 1);
    vLumaPosition = aLumaPosition;
    vChromaPosition = aChromaPosition;
}
`,fragment:`// inspired by https://github.com/mbebenita/Broadway/blob/master/Player/canvas.js

precision mediump float;

uniform sampler2D uTextureY;
uniform sampler2D uTextureCb;
uniform sampler2D uTextureCr;
varying vec2 vLumaPosition;
varying vec2 vChromaPosition;
void main() {
   // Y, Cb, and Cr planes are uploaded as ALPHA textures.
   float fY = texture2D(uTextureY, vLumaPosition).w;
   float fCb = texture2D(uTextureCb, vChromaPosition).w;
   float fCr = texture2D(uTextureCr, vChromaPosition).w;

   // Premultipy the Y...
   float fYmul = fY * 1.1643828125;

   // And convert that to RGB!
   gl_FragColor = vec4(
     fYmul + 1.59602734375 * fCr - 0.87078515625,
     fYmul - 0.39176171875 * fCb - 0.81296875 * fCr + 0.52959375,
     fYmul + 2.017234375   * fCb - 1.081390625,
     1
   );
}
`,vertexStripe:`precision mediump float;

attribute vec2 aPosition;
attribute vec2 aTexturePosition;
varying vec2 vTexturePosition;

void main() {
    gl_Position = vec4(aPosition, 0, 1);
    vTexturePosition = aTexturePosition;
}
`,fragmentStripe:`// extra 'stripe' texture fiddling to work around IE 11's poor performance on gl.LUMINANCE and gl.ALPHA textures

precision mediump float;

uniform sampler2D uStripe;
uniform sampler2D uTexture;
varying vec2 vTexturePosition;
void main() {
   // Y, Cb, and Cr planes are mapped into a pseudo-RGBA texture
   // so we can upload them without expanding the bytes on IE 11
   // which doesn't allow LUMINANCE or ALPHA textures
   // The stripe textures mark which channel to keep for each pixel.
   // Each texture extraction will contain the relevant value in one
   // channel only.

   float fLuminance = dot(
      texture2D(uStripe, vTexturePosition),
      texture2D(uTexture, vTexturePosition)
   );

   gl_FragColor = vec4(0, 0, 0, fLuminance);
}
`}});var sa=Et((Dy,oa)=>{(function(){"use strict";var r=un(),e=na();function t(i){var o=this,n=t.contextForCanvas(i),s=!1;if(n===null)throw new Error("WebGL unavailable");function a(){if(s&&(m=n.getError(),m!==0))throw new Error("GL error "+m)}function c(S,C){var D=n.createShader(S);if(n.shaderSource(D,C),n.compileShader(D),!n.getShaderParameter(D,n.COMPILE_STATUS)){var M=n.getShaderInfoLog(D);throw n.deleteShader(D),new Error("GL shader compilation for "+S+" failed: "+M)}return D}var l,u,m,p=new Float32Array([-1,-1,1,-1,-1,1,-1,1,1,-1,1,1]),d={},f={},g={},b,x,w,v,R,k,L,P,I,y,T;function _(S,C){return(!d[S]||C)&&(d[S]=n.createTexture()),d[S]}function ee(S,C,D,M,z){var ce=!d[S]||C,Ie=_(S,C);if(n.activeTexture(n.TEXTURE0),t.stripe){var Ee=!d[S+"_temp"]||C,st=_(S+"_temp",C);n.bindTexture(n.TEXTURE_2D,st),Ee?(n.texParameteri(n.TEXTURE_2D,n.TEXTURE_WRAP_S,n.CLAMP_TO_EDGE),n.texParameteri(n.TEXTURE_2D,n.TEXTURE_WRAP_T,n.CLAMP_TO_EDGE),n.texParameteri(n.TEXTURE_2D,n.TEXTURE_MIN_FILTER,n.NEAREST),n.texParameteri(n.TEXTURE_2D,n.TEXTURE_MAG_FILTER,n.NEAREST),n.texImage2D(n.TEXTURE_2D,0,n.RGBA,D/4,M,0,n.RGBA,n.UNSIGNED_BYTE,z)):n.texSubImage2D(n.TEXTURE_2D,0,0,0,D/4,M,n.RGBA,n.UNSIGNED_BYTE,z);var He=d[S+"_stripe"],Ve=!He||C;Ve&&(He=_(S+"_stripe",C)),n.bindTexture(n.TEXTURE_2D,He),Ve&&(n.texParameteri(n.TEXTURE_2D,n.TEXTURE_WRAP_S,n.CLAMP_TO_EDGE),n.texParameteri(n.TEXTURE_2D,n.TEXTURE_WRAP_T,n.CLAMP_TO_EDGE),n.texParameteri(n.TEXTURE_2D,n.TEXTURE_MIN_FILTER,n.NEAREST),n.texParameteri(n.TEXTURE_2D,n.TEXTURE_MAG_FILTER,n.NEAREST),n.texImage2D(n.TEXTURE_2D,0,n.RGBA,D,1,0,n.RGBA,n.UNSIGNED_BYTE,be(D,1)))}else n.bindTexture(n.TEXTURE_2D,Ie),ce?(n.texParameteri(n.TEXTURE_2D,n.TEXTURE_WRAP_S,n.CLAMP_TO_EDGE),n.texParameteri(n.TEXTURE_2D,n.TEXTURE_WRAP_T,n.CLAMP_TO_EDGE),n.texParameteri(n.TEXTURE_2D,n.TEXTURE_MIN_FILTER,n.LINEAR),n.texParameteri(n.TEXTURE_2D,n.TEXTURE_MAG_FILTER,n.LINEAR),n.texImage2D(n.TEXTURE_2D,0,n.ALPHA,D,M,0,n.ALPHA,n.UNSIGNED_BYTE,z)):n.texSubImage2D(n.TEXTURE_2D,0,0,0,D,M,n.ALPHA,n.UNSIGNED_BYTE,z)}function Y(S,C,D,M){var z=d[S];n.useProgram(u);var ce=f[S];(!ce||C)&&(n.activeTexture(n.TEXTURE0),n.bindTexture(n.TEXTURE_2D,z),n.texParameteri(n.TEXTURE_2D,n.TEXTURE_WRAP_S,n.CLAMP_TO_EDGE),n.texParameteri(n.TEXTURE_2D,n.TEXTURE_WRAP_T,n.CLAMP_TO_EDGE),n.texParameteri(n.TEXTURE_2D,n.TEXTURE_MIN_FILTER,n.LINEAR),n.texParameteri(n.TEXTURE_2D,n.TEXTURE_MAG_FILTER,n.LINEAR),n.texImage2D(n.TEXTURE_2D,0,n.RGBA,D,M,0,n.RGBA,n.UNSIGNED_BYTE,null),ce=f[S]=n.createFramebuffer()),n.bindFramebuffer(n.FRAMEBUFFER,ce),n.framebufferTexture2D(n.FRAMEBUFFER,n.COLOR_ATTACHMENT0,n.TEXTURE_2D,z,0);var Ie=d[S+"_temp"];n.activeTexture(n.TEXTURE1),n.bindTexture(n.TEXTURE_2D,Ie),n.uniform1i(L,1);var Ee=d[S+"_stripe"];n.activeTexture(n.TEXTURE2),n.bindTexture(n.TEXTURE_2D,Ee),n.uniform1i(k,2),n.bindBuffer(n.ARRAY_BUFFER,b),n.enableVertexAttribArray(x),n.vertexAttribPointer(x,2,n.FLOAT,!1,0,0),n.bindBuffer(n.ARRAY_BUFFER,v),n.enableVertexAttribArray(R),n.vertexAttribPointer(R,2,n.FLOAT,!1,0,0),n.viewport(0,0,D,M),n.drawArrays(n.TRIANGLES,0,p.length/2),n.bindFramebuffer(n.FRAMEBUFFER,null)}function G(S,C,D){n.activeTexture(C),n.bindTexture(n.TEXTURE_2D,d[S]),n.texParameteri(n.TEXTURE_2D,n.TEXTURE_WRAP_S,n.CLAMP_TO_EDGE),n.texParameteri(n.TEXTURE_2D,n.TEXTURE_WRAP_T,n.CLAMP_TO_EDGE),n.texParameteri(n.TEXTURE_2D,n.TEXTURE_MIN_FILTER,n.LINEAR),n.texParameteri(n.TEXTURE_2D,n.TEXTURE_MAG_FILTER,n.LINEAR),n.uniform1i(n.getUniformLocation(l,S),D)}function be(S){if(g[S])return g[S];for(var C=S,D=new Uint32Array(C),M=0;M<C;M+=4)D[M]=255,D[M+1]=65280,D[M+2]=16711680,D[M+3]=4278190080;return g[S]=new Uint8Array(D.buffer)}function K(S,C){var D=c(n.VERTEX_SHADER,S),M=c(n.FRAGMENT_SHADER,C),z=n.createProgram();if(n.attachShader(z,D),n.attachShader(z,M),n.linkProgram(z),!n.getProgramParameter(z,n.LINK_STATUS)){var ce=n.getProgramInfoLog(z);throw n.deleteProgram(z),new Error("GL program linking failed: "+ce)}return z}function ht(){if(t.stripe){u=K(e.vertexStripe,e.fragmentStripe),w=n.getAttribLocation(u,"aPosition"),v=n.createBuffer();var S=new Float32Array([0,0,1,0,0,1,0,1,1,0,1,1]);n.bindBuffer(n.ARRAY_BUFFER,v),n.bufferData(n.ARRAY_BUFFER,S,n.STATIC_DRAW),R=n.getAttribLocation(u,"aTexturePosition"),k=n.getUniformLocation(u,"uStripe"),L=n.getUniformLocation(u,"uTexture")}l=K(e.vertex,e.fragment),b=n.createBuffer(),n.bindBuffer(n.ARRAY_BUFFER,b),n.bufferData(n.ARRAY_BUFFER,p,n.STATIC_DRAW),x=n.getAttribLocation(l,"aPosition"),P=n.createBuffer(),I=n.getAttribLocation(l,"aLumaPosition"),y=n.createBuffer(),T=n.getAttribLocation(l,"aChromaPosition")}return o.drawFrame=function(S){var C=S.format,D=!l||i.width!==C.displayWidth||i.height!==C.displayHeight;if(D&&(i.width=C.displayWidth,i.height=C.displayHeight,o.clear()),l||ht(),D){var M=function(z,ce,Ie){var Ee=C.cropLeft/Ie,st=(C.cropLeft+C.cropWidth)/Ie,He=(C.cropTop+C.cropHeight)/C.height,Ve=C.cropTop/C.height,$=new Float32Array([Ee,He,st,He,Ee,Ve,Ee,Ve,st,He,st,Ve]);n.bindBuffer(n.ARRAY_BUFFER,z),n.bufferData(n.ARRAY_BUFFER,$,n.STATIC_DRAW)};M(P,I,S.y.stride),M(y,T,S.u.stride*C.width/C.chromaWidth)}ee("uTextureY",D,S.y.stride,C.height,S.y.bytes),ee("uTextureCb",D,S.u.stride,C.chromaHeight,S.u.bytes),ee("uTextureCr",D,S.v.stride,C.chromaHeight,S.v.bytes),t.stripe&&(Y("uTextureY",D,S.y.stride,C.height),Y("uTextureCb",D,S.u.stride,C.chromaHeight),Y("uTextureCr",D,S.v.stride,C.chromaHeight)),n.useProgram(l),n.viewport(0,0,i.width,i.height),G("uTextureY",n.TEXTURE0,0),G("uTextureCb",n.TEXTURE1,1),G("uTextureCr",n.TEXTURE2,2),n.bindBuffer(n.ARRAY_BUFFER,b),n.enableVertexAttribArray(x),n.vertexAttribPointer(x,2,n.FLOAT,!1,0,0),n.bindBuffer(n.ARRAY_BUFFER,P),n.enableVertexAttribArray(I),n.vertexAttribPointer(I,2,n.FLOAT,!1,0,0),n.bindBuffer(n.ARRAY_BUFFER,y),n.enableVertexAttribArray(T),n.vertexAttribPointer(T,2,n.FLOAT,!1,0,0),n.drawArrays(n.TRIANGLES,0,p.length/2)},o.clear=function(){n.viewport(0,0,i.width,i.height),n.clearColor(0,0,0,0),n.clear(n.COLOR_BUFFER_BIT)},o.clear(),o}t.stripe=!1,t.contextForCanvas=function(i){var o={preferLowPowerToHighPerformance:!0,powerPreference:"low-power",failIfMajorPerformanceCaveat:!0,preserveDrawingBuffer:!0};return i.getContext("webgl",o)||i.getContext("experimental-webgl",o)},t.isAvailable=function(){var i=document.createElement("canvas"),o;i.width=1,i.height=1;try{o=t.contextForCanvas(i)}catch{return!1}if(o){var n=o.TEXTURE0,s=4,a=4,c=o.createTexture(),l=new Uint8Array(s*a),u=t.stripe?s/4:s,m=t.stripe?o.RGBA:o.ALPHA,p=t.stripe?o.NEAREST:o.LINEAR;o.activeTexture(n),o.bindTexture(o.TEXTURE_2D,c),o.texParameteri(o.TEXTURE_2D,o.TEXTURE_WRAP_S,o.CLAMP_TO_EDGE),o.texParameteri(o.TEXTURE_2D,o.TEXTURE_WRAP_T,o.CLAMP_TO_EDGE),o.texParameteri(o.TEXTURE_2D,o.TEXTURE_MIN_FILTER,p),o.texParameteri(o.TEXTURE_2D,o.TEXTURE_MAG_FILTER,p),o.texImage2D(o.TEXTURE_2D,0,m,u,a,0,m,o.UNSIGNED_BYTE,l);var d=o.getError();return!d}else return!1},t.prototype=Object.create(r.prototype),oa.exports=t})()});var ca=Et((Ly,aa)=>{(function(){"use strict";var r=un(),e=ra(),t=sa(),i={FrameSink:r,SoftwareFrameSink:e,WebGLFrameSink:t,attach:function(o,n){n=n||{};var s="webGL"in n?n.webGL:t.isAvailable();return s?new t(o,n):new e(o,n)}};aa.exports=i})()});var U=class{#e;get promise(){return this.#e}#t;#r;#i="running";get state(){return this.#i}constructor(){this.#e=new Promise((e,t)=>{this.#t=e,this.#r=t})}resolve=e=>{this.#t(e),this.#i="resolved"};reject=e=>{this.#r(e),this.#i="rejected"}};var Rr=class{nextId;pendingResolvers=new Map;constructor(e=0){this.nextId=e}add(){let e=this.nextId++,t=new U;return this.pendingResolvers.set(e,t),[e,t.promise]}getResolver(e){if(!this.pendingResolvers.has(e))return null;let t=this.pendingResolvers.get(e);return this.pendingResolvers.delete(e),t}resolve(e,t){let i=this.getResolver(e);return i!==null?(i.resolve(t),!0):!1}reject(e,t){let i=this.getResolver(e);return i!==null?(i.reject(t),!0):!1}};function Dr(r){return new Promise(e=>{globalThis.setTimeout(()=>e(),r)})}function Qe(r){return typeof r=="object"&&r!==null&&"then"in r}function bn(r,e){for(;;){let{done:t,value:i}=r.next(e);if(t)return i;if(Qe(i))return i.then(o=>bn(r,{resolved:o}),o=>bn(r,{error:o}));e=i}}function Yt(r,e){function t(...i){let o=r.call(this,function*(n){if(Qe(n)){let s=yield n;if("resolved"in s)return s.resolved;throw s.error}return n},...i);return bn(o,void 0)}return e?t.bind(e):t}function wo(r){return(e,t)=>{if("buffer"in t){let i=r(e,t);return t.buffer.set(i,t.index),i.length}else return r(e,t)}}function yo(r,e){return(t,i)=>{if("buffer"in i)return i.index??=0,e(t,i),r;{let o=new Uint8Array(r);return e(t,{buffer:o,index:0,littleEndian:i.littleEndian}),o}}}function Ea(r,e,t,i,o){let n={size:r,type:e,serialize:e==="default"?wo(t):yo(r,t),deserialize:Yt(i),omitInit:o?.omitInit};return o?.init&&(n.init=o.init),n}var Je=Ea;var H=new Uint8Array(0);function va(r,e,t,i){e.length<i?(r.set(e,t),r.fill(0,t+e.length,t+i)):e.length===i?r.set(e,t):r.set(e.subarray(0,i),t)}function q(r,e){if(typeof r=="number"){let o,n,s;return r===0?(o=()=>{},e?n=function*(){return e.convert(H)}:n=function*(){return H}):(o=(a,{buffer:c,index:l})=>va(c,a,l,r),e?(n=function*(a,c){let l=c.readExactly(r);return e.convert(yield*a(l))},s=a=>e.back(a)):n=function*(a,c){return c.readExactly(r)}),Je(r,"byob",o,n,{init:s})}if((typeof r=="object"||typeof r=="function")&&"serialize"in r){let o,n;return e?(o=function*(s,a,c){let l=yield*s(r.deserialize(a,c)),u=l!==0?a.readExactly(l):H;return e.convert(yield*s(u))},n=s=>e.back(s)):o=function*(s,a,c){let l=yield*s(r.deserialize(a,c));return l!==0?a.readExactly(l):H},Je(r.size,"default",(s,{littleEndian:a})=>{if(r.type==="default"){let c=r.serialize(s.length,{littleEndian:a});if(s.length===0)return c;let l=new Uint8Array(c.length+s.length);return l.set(c,0),l.set(s,c.length),l}else{let c=new Uint8Array(r.size+s.length);return r.serialize(s.length,{buffer:c,index:0,littleEndian:a}),c.set(s,r.size),c}},o,{init:n})}if(typeof r=="string"){let o,n;return e?(o=function*(s,a,{dependencies:c}){let l=c[r],u=l!==0?a.readExactly(l):H;return e.convert(yield*s(u))},n=(s,a)=>{let c=e.back(s);return a[r]=c.length,c}):(o=function*(s,a,{dependencies:c}){let l=c[r];return l!==0?a.readExactly(l):H},n=(s,a)=>{let c=s;return a[r]=c.length,c}),Je(0,"default",s=>s,o,{init:n})}let t,i;return e?(t=function*(o,n,{dependencies:s}){let a=s[r.field],c=r.convert(a),l=c!==0?n.readExactly(c):H;return e.convert(yield*o(l))},i=(o,n)=>{let s=e.back(o);return n[r.field]=r.back(s.length),s}):(t=function*(o,n,{dependencies:s}){let a=s[r.field],c=r.convert(a);return c!==0?n.readExactly(c):H},i=(o,n)=>{let s=o;return n[r.field]=r.back(s.length),s}),Je(0,"default",o=>o,t,{init:i})}var et=class extends Error{constructor(){super("ExactReadable ended")}},Lr=class{#e;#t;get position(){return this.#t}constructor(e){this.#e=e,this.#t=0}readExactly(e){if(this.#t+e>this.#e.length)throw new et;let t=this.#e.subarray(this.#t,this.#t+e);return this.#t+=e,t}};var Nr=class extends Error{constructor(e){super(e)}},En=class extends Nr{constructor(){super("The underlying readable was ended before the struct was fully deserialized")}},Dt=class extends Nr{constructor(){super("The underlying readable doesn't contain any more struct")}};function E(r,e){let t=Object.entries(r),i=0,o=!0;for(let[,a]of t)i+=a.size,o&&a.type!=="byob"&&(o=!1);let n=e.littleEndian,s=e.extra?Object.getOwnPropertyDescriptors(e.extra):void 0;return{littleEndian:n,fields:r,extra:e.extra,type:o?"byob":"default",size:i,serialize(a,c){let l={...a};for(let[x,w]of t)if(x in l&&"init"in w){let v=w.init?.(l[x],l);l[x]=v}let u=new Array(t.length),m=new Array(t.length);{let x={littleEndian:n};for(let[w,[v,R]]of t.entries())R.type==="byob"?u[w]=R.size:(m[w]=R.serialize(l[v],x),u[w]=m[w].length)}let p=u.reduce((x,w)=>x+w,0),d,f,g;if(c instanceof Uint8Array){if(c.length<p)throw new Error("Buffer too small");d=!0,f=c,g=0}else if(typeof c=="object"&&"buffer"in c){if(d=!0,f=c.buffer,g=c.index??0,f.length-g<p)throw new Error("Buffer too small")}else d=!1,f=new Uint8Array(p),g=0;let b={buffer:f,index:g,littleEndian:n};for(let[x,[w,v]]of t.entries())m[x]?f.set(m[x],b.index):v.serialize(l[w],b),b.index+=u[x];return d?p:f},deserialize:Yt(function*(a,c){let l=c.position,u={},m={dependencies:u,littleEndian:n};try{for(let[p,d]of t)u[p]=yield*a(d.deserialize(c,m))}catch(p){throw p instanceof et?c.position===l?new Dt:new En:p}return s&&Object.defineProperties(u,s),e.postDeserialize?e.postDeserialize.call(u,u):u})}}function tt(r,e,t){return E(Object.assign({},r.fields,e),{littleEndian:t?.littleEndian??r.littleEndian,extra:r.extra,postDeserialize:t?.postDeserialize})}function vn(r,e,t){return t?(r[e]|r[e+1]<<8)<<16>>16:(r[e]<<8|r[e+1])<<16>>16}function Sn(r,e,t,i){i?(r[e]=t,r[e+1]=t>>8):(r[e]=t>>8,r[e+1]=t)}function bo(r,e,t){return t?r[e]|r[e+1]<<8|r[e+2]<<16|r[e+3]<<24:r[e]<<24|r[e+1]<<16|r[e+2]<<8|r[e+3]}function Eo(r,e,t,i){i?(r[e]=t,r[e+1]=t>>8,r[e+2]=t>>16,r[e+3]=t>>24):(r[e]=t>>24,r[e+1]=t>>16,r[e+2]=t>>8,r[e+3]=t)}function vo(r,e,t){r[e]=Number(t&0xffn),r[e+1]=Number(t>>8n&0xffn),r[e+2]=Number(t>>16n&0xffn),r[e+3]=Number(t>>24n&0xffn),r[e+4]=Number(t>>32n&0xffn),r[e+5]=Number(t>>40n&0xffn),r[e+6]=Number(t>>48n&0xffn),r[e+7]=Number(t>>56n&0xffn)}function So(r,e,t){r[e]=Number(t>>56n&0xffn),r[e+1]=Number(t>>48n&0xffn),r[e+2]=Number(t>>40n&0xffn),r[e+3]=Number(t>>32n&0xffn),r[e+4]=Number(t>>24n&0xffn),r[e+5]=Number(t>>16n&0xffn),r[e+6]=Number(t>>8n&0xffn),r[e+7]=Number(t&0xffn)}function To(r,e){return r[e]<<8|r[e+1]}function kr(r,e,t){return t?r[e]|r[e+1]<<8:r[e+1]|r[e]<<8}function Ur(r,e,t,i){i?(r[e]=t,r[e+1]=t>>8):(r[e]=t>>8,r[e+1]=t)}function vt(r,e){return(r[e]|r[e+1]<<8|r[e+2]<<16|r[e+3]<<24)>>>0}function Mr(r,e){return(r[e]<<24|r[e+1]<<16|r[e+2]<<8|r[e+3])>>>0}function Co(r,e,t){return t?(r[e]|r[e+1]<<8|r[e+2]<<16|r[e+3]<<24)>>>0:(r[e]<<24|r[e+1]<<16|r[e+2]<<8|r[e+3])>>>0}function Ao(r,e,t){r[e]=t,r[e+1]=t>>8,r[e+2]=t>>16,r[e+3]=t>>24}function Po(r,e,t,i){i?(r[e]=t,r[e+1]=t>>8,r[e+2]=t>>16,r[e+3]=t>>24):(r[e]=t>>24,r[e+1]=t>>16,r[e+2]=t>>8,r[e+3]=t)}function Io(r,e){return BigInt(r[e])<<56n|BigInt(r[e+1])<<48n|BigInt(r[e+2])<<40n|BigInt(r[e+3])<<32n|BigInt(r[e+4])<<24n|BigInt(r[e+5])<<16n|BigInt(r[e+6])<<8n|BigInt(r[e+7])}function Ro(r,e,t){return t?BigInt(r[e])|BigInt(r[e+1])<<8n|BigInt(r[e+2])<<16n|BigInt(r[e+3])<<24n|BigInt(r[e+4])<<32n|BigInt(r[e+5])<<40n|BigInt(r[e+6])<<48n|BigInt(r[e+7])<<56n:BigInt(r[e])<<56n|BigInt(r[e+1])<<48n|BigInt(r[e+2])<<40n|BigInt(r[e+3])<<32n|BigInt(r[e+4])<<24n|BigInt(r[e+5])<<16n|BigInt(r[e+6])<<8n|BigInt(r[e+7])}function Do(r,e,t,i){i?(r[e]=Number(t&0xffn),r[e+1]=Number(t>>8n&0xffn),r[e+2]=Number(t>>16n&0xffn),r[e+3]=Number(t>>24n&0xffn),r[e+4]=Number(t>>32n&0xffn),r[e+5]=Number(t>>40n&0xffn),r[e+6]=Number(t>>48n&0xffn),r[e+7]=Number(t>>56n&0xffn)):(r[e]=Number(t>>56n&0xffn),r[e+1]=Number(t>>48n&0xffn),r[e+2]=Number(t>>40n&0xffn),r[e+3]=Number(t>>32n&0xffn),r[e+4]=Number(t>>24n&0xffn),r[e+5]=Number(t>>16n&0xffn),r[e+6]=Number(t>>8n&0xffn),r[e+7]=Number(t&0xffn))}function fr(r,e,t){let i=(()=>i);return Object.assign(i,Je(r,"byob",e,t)),i}var N=fr(1,(r,{buffer:e,index:t})=>{e[t]=r},function*(r,e){return(yield*r(e.readExactly(1)))[0]});var O=fr(2,(r,{buffer:e,index:t,littleEndian:i})=>{Ur(e,t,r,i)},function*(r,e,{littleEndian:t}){let i=yield*r(e.readExactly(2));return kr(i,0,t)});var h=fr(4,(r,{buffer:e,index:t,littleEndian:i})=>{Po(e,t,r,i)},function*(r,e,{littleEndian:t}){let i=yield*r(e.readExactly(4));return Co(i,0,t)}),Lt=fr(4,(r,{buffer:e,index:t,littleEndian:i})=>{Eo(e,t,r,i)},function*(r,e,{littleEndian:t}){let i=yield*r(e.readExactly(4));return bo(i,0,t)}),ve=fr(8,(r,{buffer:e,index:t,littleEndian:i})=>{Do(e,t,r,i)},function*(r,e,{littleEndian:t}){let i=yield*r(e.readExactly(8));return Ro(i,0,t)});var{TextEncoder:Sa,TextDecoder:Ta}=globalThis,Ca=new Sa,Aa=new Ta;function Re(r){return Ca.encode(r)}function je(r){return Aa.decode(r)}var X=(r=>{let e=q(r,{convert:je,back:Re});return e.as=()=>e,e});var{AbortController:at}=globalThis,de=(()=>{let{ReadableStream:r}=globalThis;return r.from||(r.from=function(e){let t=Symbol.asyncIterator in e?e[Symbol.asyncIterator]():e[Symbol.iterator]();return new r({async pull(i){let o=await t.next();if(o.done){i.close();return}i.enqueue(o.value)},async cancel(i){await t.return?.(i)}})}),(!r.prototype[Symbol.asyncIterator]||!r.prototype.values)&&(r.prototype.values=async function*(e){let t=this.getReader();try{for(;;){let{done:i,value:o}=await t.read();if(i)return;yield o}}finally{e?.preventCancel||await t.cancel(),t.releaseLock()}},r.prototype[Symbol.asyncIterator]=r.prototype.values),r})(),{WritableStream:B,TransformStream:Ue}=globalThis;var Br=class{#e;#t=!1;enqueue(e,t=!1){if(this.#t)throw new Error("TaskQueue is disposed");if(!this.#e)try{let o=e();return Qe(o)&&(this.#e=o.then(()=>{},n=>{if(t)throw n})),o}catch(o){if(t){let n=Promise.reject(o);n.catch(()=>{}),this.#e=n}throw o}let i=this.#e.then(()=>{if(this.#t)throw new Error("TaskQueue is disposed");return e()});return this.#e=i.then(()=>{},o=>{if(t||this.#t)throw o}),i}dispose(){this.#t=!0}};var W=class extends de{constructor(e,t,i){let o,n=new Br,s=!1,a,c=new at,l=!1,u=d=>{if(i?.({source:"producer",operation:"enqueue",value:d,phase:"start"}),c.signal.aborted)return i?.({source:"producer",operation:"enqueue",value:d,phase:"ignored"}),!1;if(o.desiredSize===null)throw o.enqueue(d),new Error("unreachable");return s?(s=!1,o.enqueue(d),i?.({source:"producer",operation:"enqueue",value:d,phase:"complete"}),!0):o.desiredSize<=0?(i?.({source:"producer",operation:"enqueue",value:d,phase:"waiting"}),a=new U,a.promise.then(()=>(o.enqueue(d),i?.({source:"producer",operation:"enqueue",value:d,phase:"complete"}),!0),()=>(i?.({source:"producer",operation:"enqueue",value:d,phase:"ignored"}),!1))):(o.enqueue(d),i?.({source:"producer",operation:"enqueue",value:d,phase:"complete"}),!0)},m=d=>{if(i?.({source:"producer",operation:"close",explicit:d,phase:"start"}),c.signal.aborted||l&&!d){i?.({source:"producer",operation:"close",explicit:d,phase:"ignored"});return}o.close(),l=!0,a?.reject(),i?.({source:"producer",operation:"close",explicit:d,phase:"complete"})},p=(d,f)=>{i?.({source:"producer",operation:"error",explicit:f,phase:"start"}),l=!0,o.error(d),a?.reject(),i?.({source:"producer",operation:"error",explicit:f,phase:"complete"})};super({start:d=>{o=d;let f=e({abortSignal:c.signal,enqueue:async g=>await n.enqueue(()=>u(g)),close(){m(!0)},error(g){p(g,!0)}});!l&&Qe(f)&&f.then(()=>m(!1),g=>p(g,!1))},pull:()=>{i?.({source:"consumer",operation:"pull",phase:"start"}),a?(a.resolve(void 0),a=void 0):t?.highWaterMark===0&&(s=!0),i?.({source:"consumer",operation:"pull",phase:"complete"})},cancel:d=>{i?.({source:"consumer",operation:"cancel",phase:"start"}),l=!0,c.abort(d),a?.reject(),i?.({source:"consumer",operation:"cancel",phase:"complete"})}},t)}};function Lo(r){try{let e=r.close();return Qe(e)?e.then(()=>!0,()=>!1):!0}catch{return!1}}async function Or(r){try{return await r.cancel(),!0}catch{return!1}}var Z=class{#e;#t=0;#r=0;#i=0;get position(){return this.#i}stream;reader;constructor(e){this.stream=e,this.reader=e.getReader()}#n(e){if(!this.#e)return;let t=this.#e.subarray(this.#t,this.#t+e);return this.#r>e?(this.#i+=e,this.#t+=e,this.#r-=e,t):(this.#i+=this.#r,this.#e=void 0,this.#t=0,this.#r=0,t)}async#o(e){let{done:t,value:i}=await this.reader.read();if(t)throw new et;return i.length>e?(this.#e=i,this.#t=e,this.#r=i.length-e,this.#i+=e,i.subarray(0,e)):(this.#i+=i.length,i)}iterateExactly(e){let t=this.#e?0:1;return{next:()=>{switch(t){case 0:{let i=this.#n(e);return i.length===e?t=2:(e-=i.length,t=1),{done:!1,value:i}}case 1:return t=3,{done:!1,value:this.#o(e).then(i=>(i.length===e?t=2:(e-=i.length,t=1),i))};case 2:return{done:!0,value:void 0};case 3:throw new Error("Can't call `next` before previous Promise resolves");default:throw new Error("unreachable")}}}}readExactly=Yt(function*(e,t){let i,o=0,n=this.#n(t);if(n){if(n.length===t)return n;i=new Uint8Array(t),i.set(n,o),o+=n.length,t-=n.length}else i=new Uint8Array(t);for(;t>0;){let s=yield*e(this.#o(t));i.set(s,o),o+=s.length,t-=s.length}return i});release(){return this.#r>0?new W(async e=>{let t=this.#e.subarray(this.#t);for(await e.enqueue(t),e.abortSignal.addEventListener("abort",()=>{Or(this.reader)});;){let{done:i,value:o}=await this.reader.read();if(i)return;await e.enqueue(o)}}):(this.reader.releaseLock(),this.stream)}async cancel(e){await this.reader.cancel(e)}};var zr=class{#e;get readable(){return this.#e}#t;get writable(){return this.#t}constructor(e){let t,i,o=new Z(new W(n=>{t=n}));this.#e=new de({async pull(n){try{let s=await e(o);n.enqueue(s)}catch(s){if(s instanceof Dt){n.close();return}throw s}},cancel:n=>i.error(n)}),this.#t=new B({start(n){i=n},async write(n){await t.enqueue(n)},abort(){t.close()},close(){t.close()}})}};var mt=class{#e="";#t=new U;#r=new B({write:e=>{this.#e+=e},close:()=>{this.#t.resolve(this.#e),this.#i.enqueue(this.#e),this.#i.close()},abort:e=>{this.#t.reject(e),this.#i.error(e)}});get writable(){return this.#r}#i;#n=new de({start:e=>{this.#i=e}});get readable(){return this.#n}constructor(){Object.defineProperties(this.#n,{then:{get:()=>this.#t.promise.then.bind(this.#t.promise)},catch:{get:()=>this.#t.promise.catch.bind(this.#t.promise)},finally:{get:()=>this.#t.promise.finally.bind(this.#t.promise)}})}},Nt=class{#e=[];#t=new U;#r=new B({write:e=>{this.#e.push(e)},close:()=>{let e,t=0;switch(this.#e.length){case 0:e=H;break;case 1:e=this.#e[0];break;default:e=new Uint8Array(this.#e.reduce((i,o)=>i+o.length,0));for(let i of this.#e)e.set(i,t),t+=i.length;break}this.#t.resolve(e),this.#i.enqueue(e),this.#i.close()},abort:e=>{this.#t.reject(e),this.#i.error(e)}});get writable(){return this.#r}#i;#n=new de({start:e=>{this.#i=e}});get readable(){return this.#n}constructor(){Object.defineProperties(this.#n,{then:{get:()=>this.#t.promise.then.bind(this.#t.promise)},catch:{get:()=>this.#t.promise.catch.bind(this.#t.promise)},finally:{get:()=>this.#t.promise.finally.bind(this.#t.promise)}})}};var Kt=class r extends de{static async enqueue(e,t){let i=new F(t);e.enqueue(i),await i.consumed}constructor(e,t){let i,o;t&&(o={},"highWaterMark"in t&&(o.highWaterMark=t.highWaterMark),"size"in t&&(o.size=n=>t.size(n.value))),super({start(n){return i={enqueue(s){return r.enqueue(n,s)},close(){n.close()},error(s){n.error(s)}},e.start?.(i)},pull(){return e.pull?.(i)},cancel(n){return e.cancel?.(n)}},o)}};var Fr=class extends de{constructor(e,t,i){let o=e.getReader({mode:"byob"}),n=new Uint8Array(t);super({async pull(s){let{done:a,value:c}=await o.read(n,{min:i});if(a){s.close();return}await Kt.enqueue(s,c),n=new Uint8Array(c.buffer)},cancel(s){return o.cancel(s)}})}};var Hr=class extends B{constructor(e){let t=e.getWriter();super({write(i){return i.tryConsume(o=>t.write(o))},abort(i){return t.abort(i)},close(){return t.close()}})}};var Wr=class extends B{static async write(e,t){let i=new F(t);await e.write(i),await i.consumed}constructor(e,t){let i;t&&(i={},"highWaterMark"in t&&(i.highWaterMark=t.highWaterMark),"size"in t&&(i.size=o=>t.size(o instanceof F?o.value:o))),super({start(o){return e.start?.(o)},write(o,n){return o.tryConsume(s=>e.write?.(s,n))},abort(o){return e.abort?.(o)},close(){return e.close?.()}},i)}};var{console:No}=globalThis,ko=No?.createTask?.bind(No)??(()=>({run(r){return r()}}));var F=class{static WritableStream=Wr;static WrapWritableStream=Hr;static ReadableStream=Kt;static WrapByteReadableStream=Fr;#e;#t;value;consumed;constructor(e){this.#e=ko("Consumable"),this.value=e,this.#t=new U,this.consumed=this.#t.promise}consume(){this.#t.resolve()}error(e){this.#t.reject(e)}tryConsume(e){try{let t=this.#e.run(()=>e(this.value));return Qe(t)?t=t.then(i=>(this.#t.resolve(),i),i=>{throw this.#t.reject(i),i}):this.#t.resolve(),t}catch(t){throw this.#t.reject(t),t}}};var Se={};le(Se,{WrapWritableStream:()=>Gr,WritableStream:()=>qr,getValue:()=>Pa,tryConsume:()=>_r});function Pa(r){return r instanceof F?r.value:r}function _r(r,e){return r instanceof F?r.tryConsume(e):e(r)}var Gr=class extends B{constructor(e){let t=e.getWriter();super({write(i){return _r(i,o=>t.write(o))},abort(i){return t.abort(i)},close(){return t.close()}})}};var qr=class extends B{constructor(e,t){let i;t&&(i={},"highWaterMark"in t&&(i.highWaterMark=t.highWaterMark),"size"in t&&(i.size=o=>t.size(o instanceof F?o.value:o))),super({start(o){return e.start?.(o)},write(o,n){return _r(o,s=>e.write?.(s,n))},abort(o){return e.abort?.(o)},close(){return e.close?.()}},i)}};var gr=class{#e;#t;#r;#i;constructor(e){this.#e=e,this.#t=new Uint8Array(e),this.#r=0,this.#i=e}*push(e){let t=0,i=e.length;if(this.#r!==0)if(i>=this.#i){if(this.#t.set(e.subarray(0,this.#i),this.#r),t+=this.#i,i-=this.#i,yield this.#t,this.#r=0,this.#i=this.#e,i===0)return}else{this.#t.set(e,this.#r),this.#r+=i,this.#i-=i;return}for(;i>=this.#e;){let o=t+this.#e;yield e.subarray(t,o),t=o,i-=this.#e}i>0&&(this.#t.set(e.subarray(t),this.#r),this.#r+=i,this.#i-=i)}flush(){if(this.#r===0)return;let e=this.#t.subarray(0,this.#r);return this.#r=0,this.#i=this.#e,e}},Vr=class extends Ue{constructor(e,t=!1){let i=t?new gr(e):void 0;super({async transform(o,n){await Se.tryConsume(o,async s=>{if(i)for(let a of i.push(s))await F.ReadableStream.enqueue(n,a);else{let a=0,c=s.length;for(;c>0;){let l=a+e;await F.ReadableStream.enqueue(n,s.subarray(a,l)),a=l,c-=e}}})},flush(o){if(i){let n=i.flush();n&&o.enqueue(n)}}})}};function Ia(r,e){return"start"in r?r.start(e):typeof r=="function"?r(e):r}var jr=class extends de{readable;#e;constructor(e,t){super({start:async i=>{let o=await Ia(e,i);this.readable=o,this.#e=this.readable.getReader()},pull:async i=>{let{done:o,value:n}=await this.#e.read().catch(s=>{throw"error"in e&&e.error(s),s});o?(i.close(),"close"in e&&await e.close?.()):i.enqueue(n)},cancel:async i=>{await this.#e.cancel(i),"cancel"in e&&await e.cancel?.(i)}},t)}};var Uo=()=>{},Xr=class{#e=[];#t=[];#r=!1;get writableClosed(){return this.#r}#i=new U;get closed(){return this.#i.promise}#n;constructor(e){this.#n=e??{}}wrapReadable(e,t){return new jr({start:i=>(this.#e.push(i),e),cancel:async()=>{await this.close()},close:async()=>{await this.dispose()}},t)}createWritable(e){let t=e.getWriter();return this.#t.push(t),new B({write:async i=>{await t.write(i)},abort:async i=>{await t.abort(i),await this.close()},close:async()=>{await t.close().catch(Uo),await this.close()}})}async close(){if(!this.#r){this.#r=!0,await this.#n.close?.()!==!1&&await this.dispose();for(let e of this.#t)e.close().catch(Uo)}}async dispose(){this.#r=!0,this.#i.resolve();for(let e of this.#e)Lo(e);await this.#n.dispose?.()}};var Mo=globalThis,ft=Mo.TextDecoderStream,jd=Mo.TextEncoderStream;var Yr=class extends Ue{constructor(e){super({transform(t,i){e(t),i.enqueue(t)}})}};function Bo(r,e){let t=e.writable.getWriter(),i=e.readable.pipeTo(r);return new B({async write(o){await t.write(o)},async close(){await t.close(),await i}})}var Kr=class extends Ue{constructor(e){let t;super({transform(i,o){t&&(i=t+i,t=void 0);let n=0;for(;n<i.length;){let s=i.indexOf(e,n);if(s===-1){t=i.substring(n);break}o.enqueue(i.substring(n,s)),n=s+1}},flush(i){t&&i.enqueue(t)}})}};var ct=class extends zr{constructor(e){super(t=>e.deserialize(t))}};var $t=class{#e=[];constructor(){this.dispose=this.dispose.bind(this)}addDisposable(e){return this.#e.push(e),e}dispose(){for(let e of this.#e)e.dispose();this.#e=[]}};var _t=class{listeners=[];constructor(){this.event=this.event.bind(this)}addEventListener(e){this.listeners.push(e);let t=()=>{let i=this.listeners.indexOf(e);i!==-1&&this.listeners.splice(i,1)};return t.dispose=t,t}event=(e,t,...i)=>{let o={listener:e,thisArg:t,args:i};return this.addEventListener(o)};fire(e){for(let t of this.listeners.slice())t.listener.call(t.thisArg,e,...t.args)}dispose(){this.listeners.length=0}};var Oo=Symbol("undefined"),lt=class extends _t{#e=Oo;addEventListener(e){return this.#e!==Oo&&e.listener.call(e.thisArg,this.#e,...e.args),super.addEventListener(e)}fire(e){this.#e=e,super.fire(e)}};var St=class extends $t{#e;get adb(){return this.#e}constructor(e){super(),this.#e=e}};var Ra=E({version:h},{littleEndian:!0}),Da=E({bpp:h,size:h,width:h,height:h,red_offset:h,red_length:h,blue_offset:h,blue_length:h,green_offset:h,green_length:h,alpha_offset:h,alpha_length:h,data:q("size")},{littleEndian:!0}),La=E({bpp:h,colorSpace:h,size:h,width:h,height:h,red_offset:h,red_length:h,blue_offset:h,blue_length:h,green_offset:h,green_length:h,alpha_offset:h,alpha_length:h,data:q("size")},{littleEndian:!0}),$r=class extends Error{constructor(e,t){super(e,t)}},Tn=class extends $r{constructor(e){super(`Unsupported FrameBuffer version ${e}`)}},Cn=class extends $r{constructor(){super("FrameBuffer is disabled by current app")}};async function zo(r){let e=await r.createSocket("framebuffer:"),t=new Z(e.readable),i;try{({version:i}=await Ra.deserialize(t))}catch(o){throw o instanceof Dt?new Cn:o}switch(i){case 1:return await Da.deserialize(t);case 2:return await La.deserialize(t);default:throw new Tn(i)}}var Zr=class extends St{reboot(e=""){return this.adb.createSocketAndWait(`reboot:${e}`)}bootloader(){return this.reboot("bootloader")}fastboot(){return this.reboot("fastboot")}recovery(){return this.reboot("recovery")}sideload(){return this.reboot("sideload")}qualcommEdlMode(){return this.reboot("edl")}powerOff(){return this.adb.subprocess.noneProtocol.spawnWaitText(["reboot","-p"])}powerButton(e=!1){let t=["input","keyevent"];return e&&t.push("--longpress"),t.push("POWER"),this.adb.subprocess.noneProtocol.spawnWaitText(t)}samsungOdin(){return this.reboot("download")}};function Fo(r){if(r.buffer instanceof ArrayBuffer)return r;let e=new Uint8Array(r.length);return e.set(r),e}var xr=class{#e;#t=[];constructor(e=!1){this.#e=e}wait(){if(!this.#e&&(this.#e=!0,this.#t.length===0))return Promise.resolve();let e=new U;return this.#t.push(e),e.promise}notifyOne(){this.#t.length!==0?this.#t.pop().resolve():this.#e=!1}dispose(){for(let e of this.#t)e.reject(new Error("The AutoResetEvent has been disposed"));this.#t.length=0}};var[_u,ne,Zt]=(()=>{let r=[],e=[];function i(o,n){let s=o.charCodeAt(0),a=n.charCodeAt(0);for(let c=s;c<=a;c+=1)r[c]=e.length,e.push(c)}return i("A","Z"),i("a","z"),i("0","9"),i("+","+"),i("/","/"),[r,e,61]})();function Pn(r){let e=r%3,t=e!==0?3-e:0;return[(r+t)/3*4,t]}function Ho(r,e){let[t,i]=Pn(r.length);if(e){if(e.length<t)throw new TypeError("output buffer is too small");if(e=e.subarray(0,t),r.buffer!==e.buffer)An(r,e,i);else if(e.byteOffset+e.length-(i+1)<=r.byteOffset+r.length)An(r,e,i);else if(e.byteOffset>=r.byteOffset-1)Na(r,e,i);else throw new TypeError("input and output cannot overlap");return t}else return e=new Uint8Array(t),An(r,e,i),e}function An(r,e,t){let i=0,o=0;for(;i<r.length-2;){let n=r[i];i+=1;let s=r[i];i+=1;let a=r[i];i+=1,e[o]=ne[n>>2],o+=1,e[o]=ne[(n&3)<<4|s>>4],o+=1,e[o]=ne[(s&15)<<2|a>>6],o+=1,e[o]=ne[a&63],o+=1}if(t===2){let n=r[i];e[o]=ne[n>>2],o+=1,e[o]=ne[(n&3)<<4],o+=1,e[o]=Zt,o+=1,e[o]=Zt}else if(t===1){let n=r[i];i+=1;let s=r[i];e[o]=ne[n>>2],o+=1,e[o]=ne[(n&3)<<4|s>>4],o+=1,e[o]=ne[(s&15)<<2],o+=1,e[o]=Zt}}function Na(r,e,t){let i=r.length-1,o=e.length-1;if(t===2){let n=r[i];i-=1,e[o]=Zt,o-=1,e[o]=Zt,o-=1,e[o]=ne[(n&3)<<4],o-=1,e[o]=ne[n>>2],o-=1}else if(t===1){let n=r[i];i-=1;let s=r[i];i-=1,e[o]=Zt,o-=1,e[o]=ne[(n&15)<<2],o-=1,e[o]=ne[(s&3)<<4|n>>4],o-=1,e[o]=ne[s>>2],o-=1}for(;i>=0;){let n=r[i];i-=1;let s=r[i];i-=1;let a=r[i];i-=1,e[o]=ne[n&63],o-=1,e[o]=ne[(s&15)<<2|n>>6],o-=1,e[o]=ne[(a&3)<<4|s>>4],o-=1,e[o]=ne[a>>2],o-=1}}function ka(r){if(r<48)throw new TypeError(`Invalid hex char ${r}`);if(r<58)return r-48;if(r<65)throw new TypeError(`Invalid hex char ${r}`);if(r<71)return r-55;if(r<97)throw new TypeError(`Invalid hex char ${r}`);if(r<103)return r-87;throw new TypeError(`Invalid hex char ${r}`)}function Wo(r){let e=0;for(let t=0;t<r.length;t+=1)e=e<<4|ka(r[t]);return e}var Qr=()=>{};function Jr(...r){throw new Error(`Unreachable. Arguments:
`+r.join(`
`))}function Go(r,e){if(r.length!==e.length)return!1;for(let t=0;t<r.length;t+=1)if(r[t]!==e[t])return!1;return!0}var qo=E({length:X(4),content:X({field:"length",convert(r){return Number.parseInt(r,16)},back(r){return r.toString(16).padStart(4,"0")}})},{littleEndian:!0}),ei=class extends Error{constructor(e){super(e)}},kt=class extends ei{constructor(){super("ADB reverse tunnel is not supported on this device when connected wirelessly.")}},Ua=tt(qo,{},{postDeserialize(r){throw r.content==="more than one device/emulator"?new kt:new ei(r.content)}});function Ma(r){let e=0;for(let t of r){if(t<48||t>57)return e;e=e*10+t-48}return e}var Ba=Re("OKAY"),ti=class extends St{#e=new Map;async createBufferedStream(e){let t=await this.adb.createSocket(e);return new Z(t.readable)}async sendRequest(e){let t=await this.createBufferedStream(e),i=await t.readExactly(4);return Go(i,Ba)||await Ua.deserialize(t),t}async list(){let e=await this.createBufferedStream("reverse:list-forward");return(await qo.deserialize(e)).content.split(`
`).filter(i=>!!i).map(i=>{let[o,n,s]=i.split(" ");return{deviceSerial:o,localName:n,remoteName:s}})}async addExternal(e,t){let i=await this.sendRequest(`reverse:forward:${e};${t}`);if(e.startsWith("tcp:")){let o=i.position;try{let n=Wo(await i.readExactly(4));e=`tcp:${Ma(await i.readExactly(n))}`}catch(n){if(!(n instanceof et&&i.position===o))throw n}}return e}async add(e,t,i){i=await this.adb.transport.addReverseTunnel(t,i);try{return e=await this.addExternal(e,i),this.#e.set(e,i),e}catch(o){throw await this.adb.transport.removeReverseTunnel(i),o}}async remove(e){let t=this.#e.get(e);t&&await this.adb.transport.removeReverseTunnel(t),await this.sendRequest(`reverse:killforward:${e}`)}async removeAll(){await this.adb.transport.clearReverseTunnels(),this.#e.clear(),await this.sendRequest("reverse:killforward-all")}};var ri=class{#e;get stdin(){return this.#e.writable}get output(){return this.#e.readable}#t;get exited(){return this.#t}constructor(e,t){if(this.#e=e,t){let i=new U;this.#e.closed.then(()=>i.resolve(void 0),o=>i.reject(o)),t.addEventListener("abort",()=>{i.reject(t.reason),this.#e.close()}),this.#t=i.promise}else this.#t=this.#e.closed}kill(){return this.#e.close()}};var ii=class{#e;#t;#r;get input(){return this.#r}get output(){return this.#e.readable}get exited(){return this.#e.closed}constructor(e){this.#e=e,this.#t=this.#e.writable.getWriter(),this.#r=new Se.WritableStream({write:t=>this.#t.write(t)})}sigint(){return this.#t.write(new Uint8Array([3]))}kill(){return this.#e.close()}};function wr(r){let e="";e+="'";let t=0;for(;;){let i=r.indexOf("'",t);if(i===-1){e+=r.substring(t);break}e+=r.substring(t,i),e+=String.raw`'\''`,t=i+1}return e+="'",e}function ni(r){let e=[],t,i=!1,o=0;for(let n=0,s=r.length;n<s;n+=1){if(i){i=!1;continue}let a=r.charAt(n);switch(a){case" ":!t&&n!==o&&(e.push(r.substring(o,n)),o=n+1);break;case"'":case'"':t?a===t&&(t=void 0):t=a;break;case"\\":i=!0;break}}return o<r.length&&e.push(r.substring(o)),e}var oi=class{#e;constructor(e){this.#e=e}spawn(e,t){return t?.throwIfAborted(),typeof e=="string"&&(e=ni(e)),this.#e(e,t)}async spawnWait(e){return await(await this.spawn(e)).output.pipeThrough(new Nt)}async spawnWaitText(e){return await(await this.spawn(e)).output.pipeThrough(new ft).pipeThrough(new mt)}};var si=class extends oi{#e;get adb(){return this.#e}constructor(e){super(async(t,i)=>{let o=await this.#e.createSocket(`exec:${t.join(" ")}`);if(i?.aborted)throw await o.close(),i.reason;return new ri(o,i)}),this.#e=e}async pty(e){return e===void 0?e="":Array.isArray(e)&&(e=e.join(" ")),new ii(await this.#e.createSocket(`shell:${e}`))}};var V={ShellV2:"shell_v2",Cmd:"cmd",StatV2:"stat_v2",ListV2:"ls_v2",FixedPushMkdir:"fixed_push_mkdir",Abb:"abb",AbbExec:"abb_exec",SendReceiveV2:"sendrecv_v2",DelayedAck:"delayed_ack"};var rt={Stdin:0,Stdout:1,Stderr:2,Exit:3,CloseStdin:4,WindowSizeChange:5},Tt=E({id:N(),data:q(h)},{littleEndian:!0});var ai=class{#e;#t;#r;get stdin(){return this.#r}#i;get stdout(){return this.#i}#n;get stderr(){return this.#n}#o;get exited(){return this.#o}constructor(e,t){this.#e=e;let i,o;this.#i=new W(s=>{i=s}),this.#n=new W(s=>{o=s});let n=new U;this.#o=n.promise,e.readable.pipeThrough(new ct(Tt)).pipeTo(new B({write:async s=>{switch(s.id){case rt.Exit:n.resolve(s.data[0]);break;case rt.Stdout:await i.enqueue(s.data);break;case rt.Stderr:await o.enqueue(s.data);break;default:break}}})).then(()=>{i.close(),o.close(),n.reject(new Error("Socket ended without exit message"))},s=>{i.error(s),o.error(s),n.reject(s)}),t&&t.addEventListener("abort",()=>{n.reject(t.reason),this.#e.close()}),this.#t=this.#e.writable.getWriter(),this.#r=new Se.WritableStream({write:async s=>{await this.#t.write(Tt.serialize({id:rt.Stdin,data:s}))},close:()=>this.#t.write(Tt.serialize({id:rt.CloseStdin,data:H}))})}kill(){return this.#e.close()}};var ci=class{#e;#t;#r;get input(){return this.#r}#i;get output(){return this.#i}#n=new U;get exited(){return this.#n.promise}constructor(e){this.#e=e;let t;this.#i=new W(i=>{t=i}),e.readable.pipeThrough(new ct(Tt)).pipeTo(new B({write:async i=>{switch(i.id){case rt.Exit:this.#n.resolve(i.data[0]);break;case rt.Stdout:await t.enqueue(i.data);break}}})).then(()=>{t.close(),this.#n.reject(new Error("Socket ended without exit message"))},i=>{t.error(i),this.#n.reject(i)}),this.#t=this.#e.writable.getWriter(),this.#r=new Se.WritableStream({write:i=>this.#o(i)})}#o(e){return this.#t.write(Tt.serialize({id:rt.Stdin,data:e}))}async resize(e,t){await this.#t.write(Tt.serialize({id:rt.WindowSizeChange,data:Re(`${e}x${t},0x0\0`)}))}sigint(){return this.#o(new Uint8Array([3]))}kill(){return this.#e.close()}};var li=class{#e;constructor(e){this.#e=e}spawn(e,t){return t?.throwIfAborted(),typeof e=="string"&&(e=ni(e)),this.#e(e,t)}async spawnWait(e){let t=await this.spawn(e),[i,o,n]=await Promise.all([t.stdout.pipeThrough(new Nt),t.stderr.pipeThrough(new Nt),t.exited]);return{stdout:i,stderr:o,exitCode:n}}async spawnWaitText(e){let t=await this.spawn(e),[i,o,n]=await Promise.all([t.stdout.pipeThrough(new ft).pipeThrough(new mt),t.stderr.pipeThrough(new ft).pipeThrough(new mt),t.exited]);return{stdout:i,stderr:o,exitCode:n}}};var di=class extends li{#e;get adb(){return this.#e}get isSupported(){return this.#e.canUseFeature(V.ShellV2)}constructor(e){super(async(t,i)=>{let o=await this.#e.createSocket(`shell,v2,raw:${t.join(" ")}`);if(i?.aborted)throw await o.close(),i.reason;return new ai(o,i)}),this.#e=e}async pty(e){let t="shell,v2,pty";return e?.terminalType&&(t+=",TERM="+e.terminalType),t+=":",e&&(typeof e.command=="string"?t+=e.command:Array.isArray(e.command)&&(t+=e.command.join(" "))),new ci(await this.#e.createSocket(t))}};var ui=class{#e;get adb(){return this.#e}#t;get noneProtocol(){return this.#t}#r;get shellProtocol(){return this.#r}constructor(e){this.#e=e,this.#t=new si(e),e.canUseFeature(V.ShellV2)&&(this.#r=new di(e))}};function Oa(r){let e=new Uint8Array(r.length);for(let t=0;t<r.length;t+=1)e[t]=r.charCodeAt(t);return e}function j(r){let e=Oa(r);return vt(e,0)}var Te={Entry:j("DENT"),Entry2:j("DNT2"),Lstat:j("STAT"),Stat:j("STA2"),Lstat2:j("LST2"),Done:j("DONE"),Data:j("DATA"),Ok:j("OKAY"),Fail:j("FAIL")},In=class extends Error{},Vo=E({message:X(h)},{littleEndian:!0,postDeserialize(r){throw new In(r.message)}});async function Qt(r,e,t){typeof e=="string"&&(e=j(e));let i=await r.readExactly(4);switch(vt(i,0)){case Te.Fail:throw await Vo.deserialize(r),new Error("Unreachable");case e:return await t.deserialize(r);default:throw new Error(`Expected '${e}', but got '${je(i)}'`)}}async function*Jt(r,e,t){for(typeof e=="string"&&(e=j(e));;){let i=await r.readExactly(4);switch(vt(i,0)){case Te.Fail:await Vo.deserialize(r),Jr();case Te.Done:await r.readExactly(t.size);return;case e:yield await t.deserialize(r);break;default:throw new Error(`Expected '${e}' or '${Te.Done}', but got '${je(i)}'`)}}}var De={List:j("LIST"),ListV2:j("LIS2"),Send:j("SEND"),SendV2:j("SND2"),Lstat:j("STAT"),Stat:j("STA2"),LstatV2:j("LST2"),Data:j("DATA"),Done:j("DONE"),Receive:j("RECV")},jo=E({id:h,arg:h},{littleEndian:!0});async function Me(r,e,t){if(typeof e=="string"&&(e=j(e)),typeof t=="number"){await r.write(jo.serialize({id:e,arg:t}));return}typeof t=="string"&&(t=Re(t)),await r.write(jo.serialize({id:e,arg:t.length})),await r.write(t)}var Rn={Directory:4,File:8,Link:10},Dn=E({mode:h,size:h,mtime:h},{littleEndian:!0,extra:{get type(){return this.mode>>12},get permission(){return this.mode&4095}},postDeserialize(r){if(r.mode===0&&r.size===0&&r.mtime===0)throw new Error("lstat error");return r}}),Ln={SUCCESS:0,EACCES:13,EEXIST:17,EFAULT:14,EFBIG:27,EINTR:4,EINVAL:22,EIO:5,EISDIR:21,ELOOP:40,EMFILE:24,ENAMETOOLONG:36,ENFILE:23,ENOENT:2,ENOMEM:12,ENOSPC:28,ENOTDIR:20,EOVERFLOW:75,EPERM:1,EROFS:30,ETXTBSY:26},za=Object.fromEntries(Object.entries(Ln).map(([r,e])=>[e,r])),pi=E({error:h(),dev:ve,ino:ve,mode:h,nlink:h,uid:h,gid:h,size:ve,atime:ve,mtime:ve,ctime:ve},{littleEndian:!0,extra:{get type(){return this.mode>>12},get permission(){return this.mode&4095}},postDeserialize(r){if(r.error)throw new Error(za[r.error]);return r}});async function Xo(r,e,t){let i=await r.lock();try{if(t)return await Me(i,De.LstatV2,e),await Qt(i,Te.Lstat2,pi);{await Me(i,De.Lstat,e);let o=await Qt(i,Te.Lstat,Dn);return{mode:o.mode,size:BigInt(o.size),mtime:BigInt(o.mtime),get type(){return o.type},get permission(){return o.permission}}}}finally{i.release()}}async function Yo(r,e){let t=await r.lock();try{return await Me(t,De.Stat,e),await Qt(t,Te.Stat,pi)}finally{t.release()}}var Fa=tt(Dn,{name:X(h)}),Ha=tt(pi,{name:X(h)});async function*Wa(r,e){let t=await r.lock();try{await Me(t,De.ListV2,e);for await(let i of Jt(t,Te.Entry2,Ha))i.error===Ln.SUCCESS&&(yield i)}finally{t.release()}}async function*Ga(r,e){let t=await r.lock();try{await Me(t,De.List,e);for await(let i of Jt(t,Te.Entry,Fa))yield i}finally{t.release()}}async function*Ko(r,e,t){if(t)yield*Wa(r,e);else for await(let i of Ga(r,e))yield{mode:i.mode,size:BigInt(i.size),mtime:BigInt(i.mtime),get type(){return i.type},get permission(){return i.permission},name:i.name}}var $o=E({data:q(h)},{littleEndian:!0});async function*qa(r,e){let t=await r.lock(),i=!1;try{await Me(t,De.Receive,e);for await(let o of Jt(t,Te.Data,$o))yield o.data;i=!0}catch(o){throw i=!0,o}finally{if(!i)for await(let o of Jt(t,Te.Data,$o));t.release()}}function Zo(r,e){return de.from(qa(r,e))}var Jo=64*1024,Va=E({unused:h},{littleEndian:!0});async function es(r,e,t,i){let o=new at;e.pipeThrough(new Vr(t,!0)).pipeTo(new Se.WritableStream({write(n){return Me(r,De.Data,n)}}),{signal:o.signal}).then(async()=>{await Me(r,De.Done,i),await r.flush()},Qr),await Qt(r,Te.Ok,Va).catch(n=>{throw o.abort(),n})}async function ja({socket:r,filename:e,file:t,type:i=Rn.File,permission:o=438,mtime:n=Date.now()/1e3|0,packetSize:s=Jo}){let a=await r.lock();try{let c=i<<12|o,l=`${e},${c.toString()}`;await Me(a,De.Send,l),await es(a,t,s,n)}finally{a.release()}}var Qo={None:0,Brotli:1,Lz4:2,Zstd:4,DryRun:2147483648},Xa=E({id:h,mode:h,flags:h()},{littleEndian:!0});async function Ya({socket:r,filename:e,file:t,type:i=Rn.File,permission:o=438,mtime:n=Date.now()/1e3|0,packetSize:s=Jo,dryRun:a=!1}){let c=await r.lock();try{await Me(c,De.SendV2,e);let l=i<<12|o,u=Qo.None;a&&(u|=Qo.DryRun),await c.write(Xa.serialize({id:De.SendV2,mode:l,flags:u})),await es(c,t,s,n)}finally{c.release()}}function ts(r){if(r.v2)return Ya(r);if(r.dryRun)throw new Error("dryRun is not supported in v1");return ja(r)}var Nn=class{#e;#t;#r;#i=new xr;#n;get position(){return this.#t.position}constructor(e,t,i,o){this.#e=e,this.#t=t,this.#r=o,this.#n=new gr(i)}#o(e){return F.WritableStream.write(this.#e,e)}async flush(){try{await this.#i.wait();let e=this.#n.flush();e&&await this.#o(e)}finally{this.#i.notifyOne()}}async write(e){try{await this.#i.wait();for(let t of this.#n.push(e))await this.#o(t)}finally{this.#i.notifyOne()}}async readExactly(e){return await this.flush(),await this.#t.readExactly(e)}release(){this.#n.flush(),this.#r.notifyOne()}async close(){await this.#t.cancel()}},hi=class{#e=new xr;#t;#r;constructor(e,t){this.#t=e,this.#r=new Nn(e.writable.getWriter(),new Z(e.readable),t,this.#e)}async lock(){return await this.#e.wait(),this.#r}async close(){await this.#r.close(),await this.#t.close()}};function Ka(r){let e=r.lastIndexOf("/");if(e===-1)throw new Error("Invalid path");return e===0?"/":r.substring(0,e)}var mi=class{_adb;_socket;#e;#t;#r;#i;#n;get supportsStat(){return this.#e}get supportsListV2(){return this.#t}get fixedPushMkdir(){return this.#r}get supportsSendReceiveV2(){return this.#i}get needPushMkdirWorkaround(){return this.#n}constructor(e,t){this._adb=e,this._socket=new hi(t,e.maxPayloadSize),this.#e=e.canUseFeature(V.StatV2),this.#t=e.canUseFeature(V.ListV2),this.#r=e.canUseFeature(V.FixedPushMkdir),this.#i=e.canUseFeature(V.SendReceiveV2),this.#n=this._adb.canUseFeature(V.ShellV2)&&!this.fixedPushMkdir}async lstat(e){return await Xo(this._socket,e,this.#e)}async stat(e){if(!this.#e)throw new Error("Not supported");return await Yo(this._socket,e)}async isDirectory(e){try{return await this.lstat(e+"/"),!0}catch{return!1}}opendir(e){return Ko(this._socket,e,this.supportsListV2)}async readdir(e){let t=[];for await(let i of this.opendir(e))t.push(i);return t}read(e){return Zo(this._socket,e)}async write(e){this.needPushMkdirWorkaround&&await this._adb.subprocess.noneProtocol.spawnWait(["mkdir","-p",wr(Ka(e.filename))]),await ts({v2:this.supportsSendReceiveV2,socket:this._socket,...e})}lockSocket(){return this._socket.lock()}dispose(){return this._socket.close()}};function rs(r){if(!(!r||r==="0"))return Number.parseInt(r,10)}var fi=class extends St{async getListenAddresses(){let e=await this.adb.getProp("service.adb.listen_addrs"),t=await this.adb.getProp("service.adb.tcp.port"),i=await this.adb.getProp("persist.adb.tcp.port");return{serviceListenAddresses:e!=""?e.split(","):[],servicePort:rs(t),persistPort:rs(i)}}async setPort(e){if(e<=0)throw new TypeError(`Invalid port ${e}`);let t=await this.adb.createSocketAndWait(`tcpip:${e}`);if(t!==`restarting in TCP mode port: ${e}
`)throw new Error(t);return t}async disable(){let e=await this.adb.createSocketAndWait("usb:");if(e!==`restarting in USB mode
`)throw new Error(e);return e}};var kn=class{#e;get transport(){return this.#e}get serial(){return this.#e.serial}get maxPayloadSize(){return this.#e.maxPayloadSize}get banner(){return this.#e.banner}get disconnected(){return this.#e.disconnected}get clientFeatures(){return this.#e.clientFeatures}get deviceFeatures(){return this.banner.features}subprocess;power;reverse;tcpip;constructor(e){this.#e=e,this.subprocess=new ui(this),this.power=new Zr(this),this.reverse=new ti(this),this.tcpip=new fi(this)}canUseFeature(e){return this.clientFeatures.includes(e)&&this.deviceFeatures.includes(e)}async createSocket(e){return this.#e.connect(e)}async createSocketAndWait(e){return await(await this.createSocket(e)).readable.pipeThrough(new ft).pipeThrough(new mt)}getProp(e){return this.subprocess.noneProtocol.spawnWaitText(["getprop",e]).then(t=>t.trim())}rm(e,t){let i=["rm"];if(t?.recursive&&i.push("-r"),t?.force&&i.push("-f"),Array.isArray(e))for(let o of e)i.push(wr(o));else i.push(wr(e));return i.push("</dev/null"),this.subprocess.noneProtocol.spawnWaitText(i)}async sync(){let e=await this.createSocket("sync:");return new mi(this,e)}async framebuffer(){return zo(this)}async close(){await this.#e.close()}};var _i={Product:"ro.product.name",Model:"ro.product.model",Device:"ro.product.device",Features:"features"},gi=class r{static parse(e){let t,i,o,n,s=[],a=e.split("::");if(a.length>1){t=a[0].trim()||void 0;let c=a[1];for(let l of c.split(";")){if(!l)continue;let u=l.split("=");if(u.length!==2)continue;let[m,p]=u;switch(m){case _i.Product:i=p;break;case _i.Model:o=p;break;case _i.Device:n=p;break;case _i.Features:s=p.split(",");break}}}return new r(t,i,o,n,s)}#e;get state(){return this.#e}#t;get product(){return this.#t}#r;get model(){return this.#r}#i;get device(){return this.#i}#n=[];get features(){return this.#n}constructor(e,t,i,o,n){this.#e=e,this.#t=t,this.#r=i,this.#i=o,this.#n=n}};function Mn(r,e,t){let i=0n;for(let o=0;o<t%8;o+=1)i=i<<8n|BigInt(r[e+o]);for(let o=e+t%8;o<e+t;o+=8){i<<=64n;let n=Io(r,o);i|=n}return i}function Bn(r,e,t,i,o){if(o)for(;i>0n;)vo(r,e,i),e+=8,i>>=64n;else{let n=e+t-8;for(;i>0n;)So(r,n,i),n-=8,i>>=64n}}function gt(r,e){e=e+1;let t=r[e];if(e+=1,t&128){let i=t&127;t=0;for(let o=0;o<i;o+=1)t=t<<8|r[e],e+=1}return{offset:e,length:t}}function ss(r){let e=gt(r,0).offset,t=gt(r,e);e=t.offset+t.length,t=gt(r,e),e=t.offset+t.length,e=gt(r,e).offset,e=gt(r,e).offset,t=gt(r,e),e=t.offset+t.length;let i=gt(r,e);e=i.offset+i.length;let o=gt(r,e);e=o.offset+o.length;let n=gt(r,e),s=Mn(r,i.offset,i.length),a=Mn(r,n.offset,n.length);return[s,a]}function is(r,e){let t=r%e;return t>0?t:t+(e>0?e:-e)}function $a(r,e){if(r=is(r,e),!r||e<2)return NaN;let t=[],i=e;for(;i;)[r,i]=[i,r%i],t.push({a:r,b:i});if(r!==1)return NaN;let o=1,n=0;for(let s=t.length-2;s>=0;s-=1)[o,n]=[n,o-n*Math.floor(t[s].a/t[s].b)];return is(n,e)}var Ut=2048/8,Za=Ut/4;function On(){return 8+Ut+Ut+4}function as(r,e){let t,i=On();if(!e)e=new Uint8Array(i),t="Uint8Array";else{if(e.length<i)throw new TypeError("output buffer is too small");t="number"}let o=new DataView(e.buffer,e.byteOffset,e.length),n=0;o.setUint32(n,Za,!0),n+=4;let[s]=ss(r),a=-$a(Number(s%2n**32n),2**32);o.setInt32(n,a,!0),n+=4,Bn(e,n,Ut,s,!0),n+=Ut;let c=2n**4096n%s;return Bn(e,n,Ut,c,!0),n+=Ut,o.setUint32(n,65537,!0),t==="Uint8Array"?e:i}function Qa(r,e,t){if(t===1n)return 0n;let i=1n;for(r=r%t;e>0n;)BigInt.asUintN(1,e)===1n&&(i=i*r%t),r=r*r%t,e>>=1n;return i}var ns=20,os=48,Ja=4,ec=5,tc=6,Un=new Uint8Array([os,13+ns,os,9,tc,5,43,14,3,2,26,ec,0,Ja,ns]);function cs(r,e){let[t,i]=ss(r),o=new Uint8Array(256),n=0;o[n]=0,n+=1,o[n]=1,n+=1;let s=o.length-Un.length-e.length-1;for(;n<s;)o[n]=255,n+=1;o[n]=0,n+=1,o.set(Un,n),n+=Un.length,o.set(e,n);let a=Qa(Mn(o,0,o.length),i,t);return Bn(o,0,o.length,a,!1),o}var Q={Auth:1213486401,Close:1163086915,Connect:1314410051,Okay:1497451343,Open:1313165391,Write:1163154007},yr=E({command:h,arg0:h,arg1:h,payloadLength:h,checksum:h,magic:Lt},{littleEndian:!0}),hh=tt(yr,{payload:q("payloadLength")});function wi(r){return r.reduce((e,t)=>e+t,0)}var xi=class extends Ue{constructor(){let e=new Uint8Array(yr.size);super({transform:async(t,i)=>{await t.tryConsume(async o=>{let n=o;n.payloadLength=n.payload.length,yr.serialize(n,e),await F.ReadableStream.enqueue(i,e),n.payloadLength&&await F.ReadableStream.enqueue(i,n.payload)})}})}};var yi={Token:1,Signature:2,PublicKey:3},rc=async function*(r,e){for await(let t of r.iterateKeys()){let i=await e();if(i.arg0!==yi.Token)return;let o=cs(t.buffer,i.payload);yield{command:Q.Auth,arg0:yi.Signature,arg1:0,payload:o}}},ic=async function*(r,e){if((await e()).arg0!==yi.Token)return;let i;for await(let c of r.iterateKeys()){i=c;break}i||(i=await r.generateKey());let o=On(),[n]=Pn(o),s=i.name?.length?Re(i.name):H,a=new Uint8Array(n+(s.length?s.length+1:0)+1);as(i.buffer,a),Ho(a.subarray(0,o),a),s.length&&(a[n]=32,a.set(s,n+1)),yield{command:Q.Auth,arg0:yi.PublicKey,arg1:0,payload:a}},ls=[rc,ic],bi=class{authenticators;#e;#t=new U;#r;constructor(e,t){this.authenticators=e,this.#e=t}#i=()=>this.#t.promise;async*#n(){for(let e of this.authenticators)for await(let t of e(this.#e,this.#i))this.#t=new U,yield t}async process(e){this.#r||(this.#r=this.#n()),this.#t.resolve(e);let t=await this.#r.next();if(t.done)throw new Error("No authenticator can handle the request");return t.value}dispose(){this.#r?.return?.()}};var br=class{#e;localId;remoteId;localCreated;service;#t;#r;get readable(){return this.#t}#i;writable;#n=!1;#o=new U;get closed(){return this.#o.promise}#c;get socket(){return this.#c}#a;#s=0;constructor(e){this.#e=e.dispatcher,this.localId=e.localId,this.remoteId=e.remoteId,this.localCreated=e.localCreated,this.service=e.service,this.#t=new W(t=>{this.#r=t}),this.writable=new Se.WritableStream({start:t=>{this.#i=t,t.signal.addEventListener("abort",()=>{this.#a?.reject(t.signal.reason)})},write:async t=>{let i=t.length,o=this.#e.options.maxPayloadSize;for(let n=0,s=o;n<i;n=s,s+=o){let a=t.subarray(n,s);await this.#l(a)}}}),this.#c=new zn(this),this.#s=e.availableWriteBytes}async#l(e){let t=e.length;for(;this.#s<t;){let i=new U;this.#a=i,await i.promise}this.#s===1/0?this.#s=-1:this.#s-=t,await this.#e.sendPacket(Q.Write,this.localId,this.remoteId,e)}async enqueue(e){await this.#r.enqueue(e)}ack(e){this.#s+=e,this.#a?.resolve()}async close(){if(!this.#n){this.#n=!0,this.#a?.reject(new Error("Socket closed"));try{this.#i.error(new Error("Socket closed"))}catch{}await this.#e.sendPacket(Q.Close,this.localId,this.remoteId,H)}}dispose(){this.#r.close(),this.#o.resolve(void 0)}},zn=class{#e;get localId(){return this.#e.localId}get remoteId(){return this.#e.remoteId}get localCreated(){return this.#e.localCreated}get service(){return this.#e.service}get readable(){return this.#e.readable}get writable(){return this.#e.writable}get closed(){return this.#e.closed}constructor(e){this.#e=e}close(){return this.#e.close()}};var Ei=class{#e=new Rr(1);#t=new Map;#r;options;#i=!1;#n=new U;get disconnected(){return this.#n.promise}#o=new Map;#c=new at;constructor(e,t){this.options=t,this.options.initialDelayedAckBytes<0&&(this.options.initialDelayedAckBytes=0),e.readable.pipeTo(new B({write:async(i,o)=>{switch(i.command){case Q.Close:await this.#a(i);break;case Q.Okay:this.#s(i);break;case Q.Open:await this.#d(i);break;case Q.Write:this.#m(i).catch(n=>{o.error(n)});break;default:throw new Error(`Unknown command: ${i.command.toString(16)}`)}}}),{preventCancel:t.preserveConnection??!1,signal:this.#c.signal}).then(()=>{this.#h()},i=>{this.#i||this.#n.reject(i),this.#h()}),this.#r=e.writable.getWriter()}async#a(e){if(e.arg0===0&&this.#e.reject(e.arg1,new Error("Socket open failed")))return;let t=this.#t.get(e.arg1);if(t){await t.close(),t.dispose(),this.#t.delete(e.arg1);return}}#s(e){let t;if(this.options.initialDelayedAckBytes!==0){if(e.payload.length!==4)throw new Error("Invalid OKAY packet. Payload size should be 4");t=vt(e.payload,0)}else{if(e.payload.length!==0)throw new Error("Invalid OKAY packet. Payload size should be 0");t=1/0}if(this.#e.resolve(e.arg1,{remoteId:e.arg0,availableWriteBytes:t}))return;let i=this.#t.get(e.arg1);if(i){i.ack(t);return}this.sendPacket(Q.Close,e.arg1,e.arg0,H)}#l(e,t,i){let o;return this.options.initialDelayedAckBytes!==0?(o=new Uint8Array(4),Ao(o,0,i)):o=H,this.sendPacket(Q.Okay,e,t,o)}async#d(e){let[t]=this.#e.add();this.#e.resolve(t,void 0);let i=e.arg0,o=e.arg1,n=je(e.payload);if(n.endsWith("\0")&&(n=n.substring(0,n.length-1)),this.options.initialDelayedAckBytes===0){if(o!==0)throw new Error("Invalid OPEN packet. arg1 should be 0");o=1/0}else if(o===0)throw new Error("Invalid OPEN packet. arg1 should be greater than 0");let s=this.#o.get(n);if(!s){await this.sendPacket(Q.Close,0,i,H);return}let a=new br({dispatcher:this,localId:t,remoteId:i,localCreated:!1,service:n,availableWriteBytes:o});try{await s(a.socket),this.#t.set(t,a),await this.#l(t,i,this.options.initialDelayedAckBytes)}catch{await this.sendPacket(Q.Close,0,i,H)}}async#m(e){let t=this.#t.get(e.arg1);if(!t)throw new Error(`Unknown local socket id: ${e.arg1}`);let i=!1,o=[(async()=>{await t.enqueue(e.payload),await this.#l(e.arg1,e.arg0,e.payload.length),i=!0})()];this.options.readTimeLimit&&o.push((async()=>{if(await Dr(this.options.readTimeLimit),!i)throw new Error(`readable of \`${t.service}\` has stalled for ${this.options.readTimeLimit} milliseconds`)})()),await Promise.race(o)}async createSocket(e){this.options.appendNullToServiceString&&(e+="\0");let[t,i]=this.#e.add();await this.sendPacket(Q.Open,t,this.options.initialDelayedAckBytes,e);let{remoteId:o,availableWriteBytes:n}=await i,s=new br({dispatcher:this,localId:t,remoteId:o,localCreated:!0,service:e,availableWriteBytes:n});return this.#t.set(t,s),s.socket}addReverseTunnel(e,t){this.#o.set(e,t)}removeReverseTunnel(e){this.#o.delete(e)}clearReverseTunnels(){this.#o.clear()}async sendPacket(e,t,i,o){if(typeof o=="string"&&(o=Re(o)),o.length>this.options.maxPayloadSize)throw new TypeError("payload too large");await F.WritableStream.write(this.#r,{command:e,arg0:t,arg1:i,payload:o,checksum:this.options.calculateChecksum?wi(o):0,magic:e^4294967295})}async close(){await Promise.all(Array.from(this.#t.values(),e=>e.close())),this.#i=!0,this.#c.abort(),this.options.preserveConnection?this.#r.releaseLock():await this.#r.close()}#h(){for(let e of this.#t.values())e.dispose();this.#n.resolve()}};var nc=16777217,ds=[V.ShellV2,V.Cmd,V.StatV2,V.ListV2,V.FixedPushMkdir,"apex",V.Abb,"fixed_push_symlink_timestamp",V.AbbExec,"remount_shell","track_app",V.SendReceiveV2,"sendrecv_v2_brotli","sendrecv_v2_lz4","sendrecv_v2_zstd","sendrecv_v2_dry_run_send",V.DelayedAck],oc=32*1024*1024,Fn=class r{static async authenticate({serial:e,connection:t,credentialStore:i,authenticators:o=ls,features:n=ds,initialDelayedAckBytes:s=oc,...a}){let c=16777217,l=1024*1024,u=new U,m=new bi(o,i),p=new at,d=t.readable.pipeTo(new B({async write(w){switch(w.command){case Q.Connect:c=Math.min(c,w.arg0),l=Math.min(l,w.arg1),u.resolve(je(w.payload));break;case Q.Auth:{let v=await m.process(w);await g(v);break}default:break}}}),{preventCancel:!0,signal:p.signal}).then(()=>{u.reject(new Error("Connection closed unexpectedly"))},w=>{u.reject(w)}),f=t.writable.getWriter();async function g(w){w.checksum=wi(w.payload),w.magic=w.command^4294967295,await F.WritableStream.write(f,w)}let b=n.slice();if(s<=0){let w=n.indexOf(V.DelayedAck);w!==-1&&b.splice(w,1)}let x;try{await g({command:Q.Connect,arg0:c,arg1:l,payload:Re(`host::features=${b.join(",")}`)}),x=await u.promise}finally{p.abort(),f.releaseLock(),await d}return new r({serial:e,connection:t,version:c,maxPayloadSize:l,banner:x,features:b,initialDelayedAckBytes:s,...a})}#e;get connection(){return this.#e}#t;#r;get serial(){return this.#r}#i;get protocolVersion(){return this.#i}get maxPayloadSize(){return this.#t.options.maxPayloadSize}#n;get banner(){return this.#n}get disconnected(){return this.#t.disconnected}#o;get clientFeatures(){return this.#o}constructor({serial:e,connection:t,version:i,banner:o,features:n=ds,initialDelayedAckBytes:s,...a}){if(this.#r=e,this.#e=t,this.#n=gi.parse(o),this.#o=n,n.includes(V.DelayedAck)){if(s<=0)throw new TypeError("`initialDelayedAckBytes` must be greater than 0 when DelayedAck feature is enabled.");this.#n.features.includes(V.DelayedAck)||(s=0)}else s=0;let c,l;i>=nc?(c=!1,l=!1):(c=!0,l=!0),this.#t=new Ei(t,{calculateChecksum:c,appendNullToServiceString:l,initialDelayedAckBytes:s,...a}),this.#i=i}connect(e){return this.#t.createSocket(e)}addReverseTunnel(e,t){return t||(t=`localabstract:reverse_${Math.random().toString().substring(2)}`),this.#t.addReverseTunnel(t,e),t}removeReverseTunnel(e){this.#t.removeReverseTunnel(e)}clearReverseTunnels(){this.#t.clearReverseTunnels()}close(){return this.#t.close()}};function us(r,e){e<0||e>=r.length||(r[e]=r[r.length-1],r.length-=1)}var vi=class extends Error{constructor(e){super("The device is already in used by another program",{cause:e})}};function Er(r,e){return typeof r=="object"&&r!==null&&"name"in r&&r.name===e}function sc(r){return r.classCode!==void 0&&r.subclassCode!==void 0&&r.protocolCode!==void 0}function ac(r,e){return r.interfaceClass===e.classCode&&r.interfaceSubclass===e.subclassCode&&r.interfaceProtocol===e.protocolCode}function cc(r,e){for(let t of r.configurations)for(let i of t.interfaces)for(let o of i.alternates)if(ac(o,e))return{configuration:t,interface_:i,alternate:o}}function ps(r){return r.toString(16).padStart(4,"0")}function Hn(r){return r.serialNumber?r.serialNumber:ps(r.vendorId)+"x"+ps(r.productId)}function hs(r){if(r.length===0)throw new TypeError("No endpoints given");let e,t;for(let i of r)switch(i.direction){case"in":if(e=i,t)return{inEndpoint:e,outEndpoint:t};break;case"out":if(t=i,e)return{inEndpoint:e,outEndpoint:t};break}throw e?t?new Error("unreachable"):new TypeError("No output endpoint found."):new TypeError("No input endpoint found.")}function lc(r,e){return e.vendorId!==void 0&&r.vendorId!==e.vendorId||e.productId!==void 0&&r.productId!==e.productId||e.serialNumber!==void 0&&Hn(r)!==e.serialNumber?!1:sc(e)?cc(r,e)||!1:!0}function er(r,e,t){if(t&&t.length>0&&er(r,t))return!1;for(let i of e){let o=lc(r,i);if(o)return o}return!1}var Si={classCode:255,subclassCode:66,protocolCode:1};function vr(r){return!r||r.length===0?[Si]:r.map(e=>({...e,classCode:e.classCode??Si.classCode,subclassCode:e.subclassCode??Si.subclassCode,protocolCode:e.protocolCode??Si.protocolCode}))}var Wn=class{#e;get device(){return this.#e}#t;get inEndpoint(){return this.#t}#r;get outEndpoint(){return this.#r}#i;get readable(){return this.#i}#n;get writable(){return this.#n}constructor(e,t,i,o){this.#e=e,this.#t=t,this.#r=i;let n=!1,s=new Xr({close:async()=>{try{n=!0,await e.raw.close()}catch{}},dispose:()=>{n=!0,o.removeEventListener("disconnect",a)}});function a(l){l.device===e.raw&&s.dispose().catch(Jr)}o.addEventListener("disconnect",a),this.#i=s.wrapReadable(new de({pull:async l=>{let u=await this.#o();u?l.enqueue(u):l.close()}},{highWaterMark:0}));let c=i.packetSize-1;this.#n=Bo(s.createWritable(new Se.WritableStream({write:async l=>{try{await e.raw.transferOut(i.endpointNumber,Fo(l)),c&&(l.length&c)===0&&await e.raw.transferOut(i.endpointNumber,H)}catch(u){if(n)return;throw u}}})),new xi)}async#o(){try{for(;;){let e=await this.#e.raw.transferIn(this.#t.endpointNumber,this.#t.packetSize);if(e.data.byteLength!==24)continue;let t=new Uint8Array(e.data.buffer),i=new Lr(t),o=yr.deserialize(i);if(o.magic===(o.command^4294967295)){if(o.payloadLength!==0){let n=await this.#e.raw.transferIn(this.#t.endpointNumber,o.payloadLength);o.payload=new Uint8Array(n.data.buffer)}else o.payload=H;return o}}}catch(e){if(Er(e,"NetworkError")&&(await new Promise(t=>{setTimeout(()=>{t()},100)}),closed))return;throw e}}},Ct=class r{static DeviceBusyError=vi;#e;#t;#r;get raw(){return this.#r}#i;get serial(){return this.#i}get name(){return this.#r.productName}constructor(e,t,i){this.#r=e,this.#i=Hn(e),this.#e=t,this.#t=i}async#n(){this.#r.opened||await this.#r.open();let{configuration:e,interface_:t,alternate:i}=this.#e;if(this.#r.configuration?.configurationValue!==e.configurationValue&&await this.#r.selectConfiguration(e.configurationValue),!t.claimed)try{await this.#r.claimInterface(t.interfaceNumber)}catch(o){throw Er(o,"NetworkError")?new r.DeviceBusyError(o):o}return t.alternate.alternateSetting!==i.alternateSetting&&await this.#r.selectAlternateInterface(t.interfaceNumber,i.alternateSetting),hs(i.endpoints)}async connect(){let{inEndpoint:e,outEndpoint:t}=await this.#n();return new Wn(this,e,t,this.#t)}};var Ti=class r{static async create(e,t={}){let i=await e.getDevices();return new r(e,i,t)}#e;#t;#r;#i=new _t;onDeviceAdd=this.#i.event;#n=new _t;onDeviceRemove=this.#n.event;#o=new lt;onListChange=this.#o.event;current=[];constructor(e,t,i={}){this.#e=vr(i.filters),this.#t=i.exclusionFilters,this.#r=e,this.current=t.map(o=>this.#c(o)).filter(o=>!!o),this.#o.fire(this.current),this.#r.addEventListener("connect",this.#a),this.#r.addEventListener("disconnect",this.#s)}#c(e){let t=er(e,this.#e,this.#t);if(t)return new Ct(e,t,this.#r)}#a=e=>{let t=this.#c(e.device);if(!t||this.current.some(o=>o.raw===t.raw))return;let i=this.current.slice();i.push(t),this.current=i,this.#i.fire([t]),this.#o.fire(this.current)};#s=e=>{let t=this.current.findIndex(i=>i.raw===e.device);if(t!==-1){let i=this.current[t],o=this.current.slice();us(o,t),this.current=o,this.#n.fire([i]),this.#o.fire(this.current)}};stop(){this.#r.removeEventListener("connect",this.#a),this.#r.removeEventListener("disconnect",this.#s),this.#i.dispose(),this.#n.dispose(),this.#o.dispose()}};var Gn=class r{static BROWSER=typeof globalThis.navigator<"u"&&globalThis.navigator.usb?new r(globalThis.navigator.usb):void 0;#e;constructor(e){this.#e=e}async requestDevice(e={}){let t=vr(e.filters);try{let i=await this.#e.requestDevice({filters:t,exclusionFilters:e.exclusionFilters}),o=er(i,t,e.exclusionFilters);return o?(this.#e.dispatchEvent(new USBConnectionEvent("connect",{device:i})),new Ct(i,o,this.#e)):void 0}catch(i){if(Er(i,"NotFoundError"))return;throw i}}async getDevices(e={}){let t=vr(e.filters),i=await this.#e.getDevices(),o=[];for(let n of i){let s=er(n,t,e.exclusionFilters);s&&o.push(new Ct(n,s,this.#e))}return o}trackDevices(e={}){return Ti.create(this.#e,e)}};function ms(){return new Promise((r,e)=>{let t=indexedDB.open("Tango",1);t.onerror=()=>{e(t.error)},t.onupgradeneeded=()=>{t.result.createObjectStore("Authentication",{autoIncrement:!0})},t.onsuccess=()=>{let i=t.result;r(i)}})}async function dc(r){let e=await ms();return new Promise((t,i)=>{let o=e.transaction("Authentication","readwrite"),s=o.objectStore("Authentication").add(r);s.onerror=()=>{i(s.error)},s.onsuccess=()=>{t()},o.onerror=()=>{i(o.error)},o.oncomplete=()=>{e.close()}})}async function uc(){let r=await ms();return new Promise((e,t)=>{let i=r.transaction("Authentication","readonly"),n=i.objectStore("Authentication").getAll();n.onerror=()=>{t(n.error)},n.onsuccess=()=>{e(n.result)},i.onerror=()=>{t(i.error)},i.oncomplete=()=>{r.close()}})}var Ci=class{#e;constructor(e="Tango"){this.#e=e}async generateKey(){let{privateKey:e}=await crypto.subtle.generateKey({name:"RSASSA-PKCS1-v1_5",modulusLength:2048,publicExponent:new Uint8Array([1,0,1]),hash:"SHA-1"},!0,["sign","verify"]),t=new Uint8Array(await crypto.subtle.exportKey("pkcs8",e));return await dc(t),{buffer:t,name:`${this.#e}@${globalThis.location.hostname}`}}async*iterateKeys(){for(let e of await uc())yield{buffer:e,name:`${this.#e}@${globalThis.location.hostname}`}}};var Le=class r{static Opus=new r("opus",1869641075,"audio/opus","opus");static Aac=new r("aac",6381923,"audio/aac","mp4a.66");static Flac=new r("flac",1718378851,"audio/flac","flac");static Raw=new r("raw",7496055,"audio/raw","");optionValue;metadataValue;mimeType;webCodecId;constructor(e,t,i,o){this.optionValue=e,this.metadataValue=t,this.mimeType=i,this.webCodecId=o}toOptionValue(){return this.optionValue}};var A={InjectKeyCode:0,InjectText:1,InjectTouch:2,InjectScroll:3,BackOrScreenOn:4,ExpandNotificationPanel:5,ExpandSettingPanel:6,CollapseNotificationPanel:7,GetClipboard:8,SetClipboard:9,SetDisplayPower:10,RotateDevice:11,UHidCreate:12,UHidInput:13,UHidDestroy:14,OpenHardKeyboardSettings:15,StartApp:16,ResetVideo:17};var Ai=class{#e=[];get parsers(){return this.#e}#t(e,t){if(this.#e[e])throw new Error(`Duplicate parser for id ${e}`);this.#e[e]=t}add(e){if(Array.isArray(e.id))for(let t of e.id)this.#t(t,e);else this.#t(e.id,e);return e}async parse(e,t){let i=this.#e[e];if(!i)throw new Error(`Unknown device message id ${e}`);return i.parse(e,t)}close(){for(let e of this.#e)e.close()}error(e){for(let t of this.#e)t.error(e)}};function pc(r){return typeof r=="object"&&r!==null&&"toOptionValue"in r&&typeof r.toOptionValue=="function"}function Mt(r,e){if(pc(r)&&(r=r.toOptionValue()),r===void 0)return e;if(typeof r!="string"&&typeof r!="number"&&typeof r!="boolean")throw new TypeError(`Invalid option value: ${JSON.stringify(r)}`);return r.toString()}var ue={H264:1748121140,H265:1748121141,AV1:6387249};var tr={};le(tr,{BackOrScreenOnControlMessage:()=>Vn,ClipboardDeviceMessage:()=>pe,ClipboardStream:()=>J,CodecOptions:()=>te,ControlMessageTypes:()=>Es,Crop:()=>re,Defaults:()=>xc,InjectScrollControlMessage:()=>Tr,InjectTouchControlMessage:()=>Pt,MediaStreamRawPacket:()=>me,PointerId:()=>oe,PtsConfig:()=>fe,ScrollController:()=>zt,SerializeOrder:()=>wc,SetClipboardControlMessage:()=>Mi,UnsignedFloat:()=>he,VideoOrientation:()=>Di,createMediaStreamTransformer:()=>Sr,createScrollController:()=>Ui,parseDisplay:()=>Ot,parseVideoStreamMetadata:()=>ki,readString:()=>_e,readU16:()=>se,readU32:()=>Ce,serialize:()=>Xn,serializeBackOrScreenOnControlMessage:()=>bs,serializeInjectTouchControlMessage:()=>Bt,serializeSetClipboardControlMessage:()=>Ae,setListDisplays:()=>Ft});var qn={Down:0,Up:1};var hc={Down:0,Up:1,Move:2,Cancel:3,Outside:4,PointerDown:5,PointerUp:6,HoverMove:7,Scroll:8,HoverEnter:9,HoverExit:10,ButtonPress:11,ButtonRelease:12},mc={None:0,Primary:1,Secondary:2,Tertiary:4,Back:8,Forward:16,StylusPrimary:32,StylusSecondary:64};var fc={Off:0,Normal:2};var At=E({type:N},{littleEndian:!1});var fs=E({type:N(A.InjectKeyCode),action:N(),keyCode:h(),repeat:h,metaState:h()},{littleEndian:!1});var _s=E({type:N,text:X(h)},{littleEndian:!1});var Pi=class{#e;constructor(e){this.#e=e.controlMessageTypes}get(e){let t=this.#e.indexOf(e);if(t===-1)throw new TypeError("Invalid or unsupported control message type");return t}fillMessageType(e,t){return e.type=this.get(t),e}};var gs=E({type:N,mode:N()},{littleEndian:!1});var xs=E({type:N,name:X(N)},{littleEndian:!1});var ws=E({type:N(A.UHidInput),id:O,data:q(O)},{littleEndian:!1}),ys=E({type:N,id:O},{littleEndian:!1});var Ii=class{#e;#t;#r;constructor(e){this.#e=e,this.#t=new Pi(e),this.#r=e.createScrollController()}injectKeyCode(e){return fs.serialize(this.#t.fillMessageType(e,A.InjectKeyCode))}injectText(e){return _s.serialize({text:e,type:this.#t.get(A.InjectText)})}injectTouch(e){return this.#e.serializeInjectTouchControlMessage(this.#t.fillMessageType(e,A.InjectTouch))}injectScroll(e){return this.#r.serializeScrollMessage(this.#t.fillMessageType(e,A.InjectScroll))}backOrScreenOn(e){return this.#e.serializeBackOrScreenOnControlMessage({action:e,type:this.#t.get(A.BackOrScreenOn)})}setDisplayPower(e){return gs.serialize({mode:e,type:this.#t.get(A.SetDisplayPower)})}expandNotificationPanel(){return At.serialize({type:this.#t.get(A.ExpandNotificationPanel)})}expandSettingPanel(){return At.serialize({type:this.#t.get(A.ExpandSettingPanel)})}collapseNotificationPanel(){return At.serialize({type:this.#t.get(A.CollapseNotificationPanel)})}rotateDevice(){return At.serialize({type:this.#t.get(A.RotateDevice)})}setClipboard(e){return this.#e.serializeSetClipboardControlMessage({...e,type:this.#t.get(A.SetClipboard)})}uHidCreate(e){if(!this.#e.serializeUHidCreateControlMessage)throw new Error("UHid not supported");return this.#e.serializeUHidCreateControlMessage(this.#t.fillMessageType(e,A.UHidCreate))}uHidInput(e){return ws.serialize(this.#t.fillMessageType(e,A.UHidInput))}uHidDestroy(e){return ys.serialize({type:this.#t.get(A.UHidDestroy),id:e})}startApp(e,t){return t?.searchByName&&(e="?"+e),t?.forceStop&&(e="+"+e),xs.serialize({type:this.#t.get(A.StartApp),name:e})}resetVideo(){return At.serialize({type:this.#t.get(A.ResetVideo)})}};var Ri=class{#e;#t;constructor(e,t){this.#e=e,this.#t=new Ii(t)}write(e){return F.WritableStream.write(this.#e,e)}injectKeyCode(e){return this.write(this.#t.injectKeyCode(e))}injectText(e){return this.write(this.#t.injectText(e))}injectTouch(e){return this.write(this.#t.injectTouch(e))}async injectScroll(e){let t=this.#t.injectScroll(e);t&&await this.write(t)}async backOrScreenOn(e){let t=this.#t.backOrScreenOn(e);t&&await this.write(t)}setScreenPowerMode(e){return this.write(this.#t.setDisplayPower(e))}expandNotificationPanel(){return this.write(this.#t.expandNotificationPanel())}expandSettingPanel(){return this.write(this.#t.expandSettingPanel())}collapseNotificationPanel(){return this.write(this.#t.collapseNotificationPanel())}rotateDevice(){return this.write(this.#t.rotateDevice())}async setClipboard(e){let t=this.#t.setClipboard(e);t instanceof Uint8Array?await this.write(t):(await this.write(t[0]),await t[1])}uHidCreate(e){return this.write(this.#t.uHidCreate(e))}uHidInput(e){return this.write(this.#t.uHidInput(e))}uHidDestroy(e){return this.write(this.#t.uHidDestroy(e))}startApp(e,t){return this.write(this.#t.startApp(e,t))}resetVideo(){return this.write(this.#t.resetVideo())}releaseLock(){this.#e.releaseLock()}async close(){await this.#e.close()}};var Vn=At;function bs(r){if(r.action===qn.Down)return Vn.serialize(r)}var pe=E({content:X(h)},{littleEndian:!1}),J=class extends W{#e;id=0;constructor(){let e;super(t=>{e=t}),this.#e=e}async parse(e,t){let i=await pe.deserialize(t);await this.#e.enqueue(i.content)}close(){this.#e.close()}error(e){this.#e.error(e)}};var Es=[A.InjectKeyCode,A.InjectText,A.InjectTouch,A.InjectScroll,A.BackOrScreenOn,A.ExpandNotificationPanel,A.CollapseNotificationPanel,A.GetClipboard,A.SetClipboard,A.SetDisplayPower,A.RotateDevice];var Di={Unlocked:-1,Portrait:0,Landscape:1,PortraitFlipped:2,LandscapeFlipped:3};function _c(r){return r.replace(/([A-Z])/g,"-$1").toLowerCase()}var gc={repeatPreviousFrameAfter:"long",maxPtsGapToEncoder:"long"},te=class r{static Empty=new r;options;constructor(e={}){for(let[t,i]of Object.entries(e))if(i!==void 0&&typeof i!="number")throw new Error(`Invalid option value for ${t}: ${String(i)}`);this.options=e}toOptionValue(){let e=Object.entries(this.options).filter(([,t])=>t!==void 0);if(e.length!==0)return e.map(([t,i])=>{let o=_c(t),n=gc[t];return n&&(o+=`:${n}`),o+=`=${i}`,o}).join(",")}},re=class{width;height;x;y;constructor(e,t,i,o){this.width=e,this.height=t,this.x=i,this.y=o}toOptionValue(){return`${this.width}:${this.height}:${this.x}:${this.y}`}};var xc={logLevel:"debug",maxSize:0,bitRate:8e6,maxFps:0,lockVideoOrientation:Di.Unlocked,tunnelForward:!1,crop:void 0,sendFrameMeta:!0,control:!0,displayId:0,showTouches:!1,stayAwake:!1,codecOptions:void 0};function Li(r,e,t){return r<e?e:r>t?t:r}var jn="/data/local/tmp/scrcpy-server.jar";function Ni(r,...e){return Object.fromEntries(Object.entries(r).filter(([t])=>!e.includes(t)))}var he=Je(2,"byob",(r,{buffer:e,index:t,littleEndian:i})=>{r=Li(r,-1,1),r=r===1?65535:r*65536,Ur(e,t,r,i)},function*(r,e,{littleEndian:t}){let i=yield*r(e.readExactly(2)),o=kr(i,0,t);return o===65535?1:o/65536}),oe={Mouse:-1n,Finger:-2n,VirtualMouse:-3n,VirtualFinger:-4n},Pt=E({type:N,action:N(),pointerId:ve,pointerX:h,pointerY:h,videoWidth:O,videoHeight:O,pressure:he,buttons:h},{littleEndian:!1});function Bt(r){return Pt.serialize(r)}var me=E({pts:ve,data:q(h)},{littleEndian:!1}),fe=1n<<63n;function Sr(r){if(!r.sendFrameMeta)return new Ue({transform(t,i){i.enqueue({type:"data",data:t})}});let e=new ct(me);return{writable:e.writable,readable:e.readable.pipeThrough(new Ue({transform(t,i){if(t.pts===fe){i.enqueue({type:"configuration",data:t.data});return}i.enqueue({type:"data",pts:t.pts,data:t.data})}}))}}function Ot(r){let e=r.match(/^\s+scrcpy --display (\d+)$/);if(e)return{id:Number.parseInt(e[1],10)}}async function _e(r,e){let t=await r.readExactly(e);return je(t.subarray(0,t.indexOf(0)))}async function se(r){let e=await r.readExactly(2);return To(e,0)}async function Ce(r){let e=await r.readExactly(4);return Mr(e,0)}async function ki(r){let e=new Z(r),t={codec:ue.H264};return t.deviceName=await _e(e,64),t.width=await se(e),t.height=await se(e),{stream:e.release(),metadata:t}}var Tr=E({type:N,pointerX:h,pointerY:h,videoWidth:O,videoHeight:O,scrollX:Lt,scrollY:Lt},{littleEndian:!1}),zt=class{#e=0;#t=0;processMessage(e){e.scrollX&&(Math.sign(e.scrollX)!==Math.sign(this.#e)?this.#e=e.scrollX:this.#e+=e.scrollX),e.scrollY&&(Math.sign(e.scrollY)!==Math.sign(this.#t)?this.#t=e.scrollY:this.#t+=e.scrollY);let t=this.#e|0;this.#e-=t;let i=this.#t|0;if(this.#t-=i,!(t===0&&i===0))return e.scrollX=t,e.scrollY=i,e}serializeScrollMessage(e){let t=this.processMessage(e);if(t)return Tr.serialize(t)}};function Ui(){return new zt}var wc=["logLevel","maxSize","bitRate","maxFps","lockVideoOrientation","tunnelForward","crop","sendFrameMeta","control","displayId","showTouches","stayAwake","codecOptions"];function Xn(r,e){return e.map(t=>Mt(r[t],"-"))}var Mi=E({type:N,content:X(h)},{littleEndian:!1});function Ae(r){return Mi.serialize(r)}function Ft(r){r.displayId=-1}var dt={};le(dt,{BackOrScreenOnControlMessage:()=>Vn,ClipboardDeviceMessage:()=>pe,ClipboardStream:()=>J,CodecOptions:()=>te,ControlMessageTypes:()=>Es,Crop:()=>re,Defaults:()=>vs,EncoderRegex:()=>yc,InjectScrollControlMessage:()=>Tr,InjectTouchControlMessage:()=>Pt,MediaStreamRawPacket:()=>me,PointerId:()=>oe,PtsConfig:()=>fe,ScrollController:()=>zt,SerializeOrder:()=>Ss,SetClipboardControlMessage:()=>Mi,UnsignedFloat:()=>he,VideoOrientation:()=>Di,createMediaStreamTransformer:()=>Sr,createScrollController:()=>Ui,parseDisplay:()=>Ot,parseEncoder:()=>rr,parseVideoStreamMetadata:()=>ki,readString:()=>_e,readU16:()=>se,readU32:()=>Ce,serialize:()=>Xn,serializeBackOrScreenOnControlMessage:()=>bs,serializeInjectTouchControlMessage:()=>Bt,serializeSetClipboardControlMessage:()=>Ae,setListDisplays:()=>Ft,setListEncoders:()=>ir});var vs={...tr.Defaults,encoderName:void 0};function rr(r,e){let t=r.match(e);if(t)return{type:"video",name:t[1]}}var yc=/^\s+scrcpy --encoder-name '([^']+)'$/;var Ss=[...tr.SerializeOrder,"encoderName"];function ir(r){r.encoderName="_"}var Bi={};le(Bi,{BackOrScreenOnControlMessage:()=>ge,ClipboardDeviceMessage:()=>pe,ClipboardStream:()=>J,CodecOptions:()=>te,ControlMessageTypes:()=>xt,Crop:()=>re,Defaults:()=>Ts,EncoderRegex:()=>Cs,InjectScrollControlMessage:()=>Tr,InjectTouchControlMessage:()=>Pt,MediaStreamRawPacket:()=>me,PointerId:()=>oe,PtsConfig:()=>fe,ScrollController:()=>zt,SerializeOrder:()=>Ne,SetClipboardControlMessage:()=>Mi,UnsignedFloat:()=>he,VideoOrientation:()=>we,createMediaStreamTransformer:()=>Sr,createScrollController:()=>Ui,parseDisplay:()=>Ot,parseEncoder:()=>rr,parseVideoStreamMetadata:()=>ki,readString:()=>_e,readU16:()=>se,readU32:()=>Ce,serialize:()=>Xn,serializeBackOrScreenOnControlMessage:()=>xe,serializeInjectTouchControlMessage:()=>Bt,serializeSetClipboardControlMessage:()=>Ae,setListDisplays:()=>Ft,setListEncoders:()=>ir});var ge=tt(dt.BackOrScreenOnControlMessage,{action:N()});function xe(r){return ge.serialize(r)}var xt=(()=>{let r=dt.ControlMessageTypes.slice();return r.splice(6,0,A.ExpandSettingPanel),r})();var we={Initial:-2,Unlocked:-1,Portrait:0,Landscape:1,PortraitFlipped:2,LandscapeFlipped:3};var Ts={...dt.Defaults,logLevel:"debug",lockVideoOrientation:we.Unlocked,powerOffOnClose:!1};var Cs=/^\s+scrcpy --encoder '([^']+)'$/;var Ne=[...dt.SerializeOrder,"powerOffOnClose"];var wt={};le(wt,{AckClipboardDeviceMessage:()=>ke,AckClipboardHandler:()=>ae,BackOrScreenOnControlMessage:()=>ge,ClipboardDeviceMessage:()=>pe,ClipboardStream:()=>J,CodecOptions:()=>te,ControlMessageTypes:()=>xt,Crop:()=>re,Defaults:()=>As,EncoderRegex:()=>Be,InjectScrollControlMessage:()=>Tr,InjectTouchControlMessage:()=>Pt,MediaStreamRawPacket:()=>me,PointerId:()=>oe,PtsConfig:()=>fe,ScrollController:()=>zt,SerializeOrder:()=>Ne,SetClipboardControlMessage:()=>ye,UnsignedFloat:()=>he,VideoOrientation:()=>we,createMediaStreamTransformer:()=>Sr,createScrollController:()=>Ui,parseDisplay:()=>Ot,parseEncoder:()=>rr,parseVideoStreamMetadata:()=>ki,readString:()=>_e,readU16:()=>se,readU32:()=>Ce,serialize:()=>Pe,serializeBackOrScreenOnControlMessage:()=>xe,serializeInjectTouchControlMessage:()=>Bt,serializeSetClipboardControlMessage:()=>Ae,setListDisplays:()=>Ft,setListEncoders:()=>ir});var As={...Bi.Defaults,clipboardAutosync:!0};var Be=/^\s+scrcpy --encoder-name '([^']+)'$/;function bc(r){return r.replace(/([A-Z])/g,"_$1").toLowerCase()}function Pe(r,e){let t=[];for(let[i,o]of Object.entries(r)){let n=Mt(o,void 0);if(n===void 0)continue;let s=Mt(e[i],void 0);n!==s&&t.push(`${bc(i)}=${n}`)}return t}var ke=E({sequence:ve},{littleEndian:!1}),ye=E({type:N,sequence:ve,paste:N(),content:X(h)},{littleEndian:!1}),ae=class{#e=new Map;#t=!1;id=1;async parse(e,t){let i=await ke.deserialize(t),o=this.#e.get(i.sequence);o&&(o.resolve(),this.#e.delete(i.sequence))}close(){for(let e of this.#e.values())e.reject();this.#e.clear(),this.#t=!0}error(e){for(let t of this.#e.values())t.reject(e);this.#e.clear(),this.#t=!0}serializeSetClipboardControlMessage(e){if(e.sequence===0n)return ye.serialize(e);if(this.#t)throw new Error;let t=new U;return this.#e.set(e.sequence,t),[ye.serialize(e),t.promise]}};var Ht={};le(Ht,{AckClipboardDeviceMessage:()=>ke,AckClipboardHandler:()=>ae,BackOrScreenOnControlMessage:()=>ge,ClipboardDeviceMessage:()=>pe,ClipboardStream:()=>J,CodecOptions:()=>te,ControlMessageTypes:()=>xt,Crop:()=>re,Defaults:()=>Ps,EncoderRegex:()=>Be,InjectScrollControlMessage:()=>zi,InjectTouchControlMessage:()=>Pt,MediaStreamRawPacket:()=>me,PointerId:()=>oe,PtsConfig:()=>fe,ScrollController:()=>nr,SerializeOrder:()=>Ne,SetClipboardControlMessage:()=>ye,UnsignedFloat:()=>he,VideoOrientation:()=>we,createMediaStreamTransformer:()=>Sr,createScrollController:()=>Yn,parseDisplay:()=>Ot,parseEncoder:()=>rr,parseVideoStreamMetadata:()=>Oi,readString:()=>_e,readU16:()=>se,readU32:()=>Ce,serialize:()=>Pe,serializeBackOrScreenOnControlMessage:()=>xe,serializeInjectTouchControlMessage:()=>Bt,serializeSetClipboardControlMessage:()=>Ae,setListDisplays:()=>Ft,setListEncoders:()=>ir});var Ps={...wt.Defaults,downsizeOnError:!0,sendDeviceMeta:!0,sendDummyByte:!0};async function Oi(r,e){return r.sendDeviceMeta?wt.parseVideoStreamMetadata(e):{stream:e,metadata:{codec:ue.H264}}}var zi=tt(wt.InjectScrollControlMessage,{buttons:Lt}),nr=class extends wt.ScrollController{serializeScrollMessage(e){let t=this.processMessage(e);if(t)return zi.serialize(t)}};function Yn(){return new nr}var Fi={};le(Fi,{AckClipboardDeviceMessage:()=>ke,AckClipboardHandler:()=>ae,BackOrScreenOnControlMessage:()=>ge,ClipboardDeviceMessage:()=>pe,ClipboardStream:()=>J,CodecOptions:()=>te,ControlMessageTypes:()=>xt,Crop:()=>re,Defaults:()=>Is,EncoderRegex:()=>Be,InjectScrollControlMessage:()=>zi,InjectTouchControlMessage:()=>Pt,MediaStreamRawPacket:()=>me,PointerId:()=>oe,PtsConfig:()=>fe,PtsKeyframe:()=>Oe,ScrollController:()=>nr,SerializeOrder:()=>Ne,SetClipboardControlMessage:()=>ye,UnsignedFloat:()=>he,VideoOrientation:()=>we,createMediaStreamTransformer:()=>ze,createScrollController:()=>Yn,parseDisplay:()=>Ot,parseEncoder:()=>rr,parseVideoStreamMetadata:()=>Oi,readString:()=>_e,readU16:()=>se,readU32:()=>Ce,serialize:()=>Pe,serializeBackOrScreenOnControlMessage:()=>xe,serializeInjectTouchControlMessage:()=>Bt,serializeSetClipboardControlMessage:()=>Ae,setListDisplays:()=>Ft,setListEncoders:()=>ir});var Is={...Ht.Defaults,cleanup:!0};var Oe=1n<<62n;function ze(r){if(!r.sendFrameMeta)return new Ue({transform(t,i){i.enqueue({type:"data",data:t})}});let e=new ct(Ht.MediaStreamRawPacket);return{writable:e.writable,readable:e.readable.pipeThrough(new Ue({transform(t,i){if(t.pts===Ht.PtsConfig){i.enqueue({type:"configuration",data:t.data});return}if(t.pts&Oe){i.enqueue({type:"data",keyframe:!0,pts:t.pts&~Oe,data:t.data});return}i.enqueue({type:"data",keyframe:!1,pts:t.pts,data:t.data})}}))}}var Rs={...Fi.Defaults,powerOn:!0};var nt={};le(nt,{AckClipboardDeviceMessage:()=>ke,AckClipboardHandler:()=>ae,BackOrScreenOnControlMessage:()=>ge,ClipboardDeviceMessage:()=>pe,ClipboardStream:()=>J,CodecOptions:()=>te,ControlMessageTypes:()=>xt,Crop:()=>re,Defaults:()=>Rs,EncoderRegex:()=>Be,InjectScrollControlMessage:()=>Ge,InjectTouchControlMessage:()=>Pt,MediaStreamRawPacket:()=>me,PointerId:()=>oe,PtsConfig:()=>fe,PtsKeyframe:()=>Oe,ScrollController:()=>Fe,SerializeOrder:()=>Ne,SetClipboardControlMessage:()=>ye,SignedFloat:()=>We,UnsignedFloat:()=>he,VideoOrientation:()=>we,createMediaStreamTransformer:()=>ze,createScrollController:()=>it,parseDisplay:()=>Ot,parseEncoder:()=>rr,parseVideoStreamMetadata:()=>Oi,readString:()=>_e,readU16:()=>se,readU32:()=>Ce,serialize:()=>Pe,serializeBackOrScreenOnControlMessage:()=>xe,serializeInjectTouchControlMessage:()=>Bt,serializeSetClipboardControlMessage:()=>Ae,setListDisplays:()=>Ft,setListEncoders:()=>ir});var We=Je(2,"byob",(r,{buffer:e,index:t,littleEndian:i})=>{r=Li(r,-1,1),r=r===1?32767:r*32768,Sn(e,t,r,i)},function*(r,e,{littleEndian:t}){let i=yield*r(e.readExactly(2)),o=vn(i,0,t);return o===32767?1:o/32768}),Ge=E({type:N(A.InjectScroll),pointerX:h,pointerY:h,videoWidth:O,videoHeight:O,scrollX:We,scrollY:We,buttons:h},{littleEndian:!1}),Fe=class{serializeScrollMessage(e){return Ge.serialize(e)}};function it(){return new Fe}var Hi={};le(Hi,{AckClipboardDeviceMessage:()=>ke,AckClipboardHandler:()=>ae,BackOrScreenOnControlMessage:()=>ge,ClipboardDeviceMessage:()=>pe,ClipboardStream:()=>J,CodecOptions:()=>te,ControlMessageTypes:()=>xt,Crop:()=>re,Defaults:()=>Ds,EncoderRegex:()=>Be,InjectScrollControlMessage:()=>Ge,InjectTouchControlMessage:()=>Xe,InstanceId:()=>qe,MediaStreamRawPacket:()=>me,PointerId:()=>oe,PtsConfig:()=>fe,PtsKeyframe:()=>Oe,ScrollController:()=>Fe,SerializeOrder:()=>Ne,SetClipboardControlMessage:()=>ye,SignedFloat:()=>We,UnsignedFloat:()=>he,VideoOrientation:()=>we,createMediaStreamTransformer:()=>ze,createScrollController:()=>it,parseAudioStreamMetadata:()=>ot,parseDisplay:()=>Kn,parseEncoder:()=>Wt,parseVideoStreamMetadata:()=>Ke,readString:()=>_e,readU16:()=>se,readU32:()=>Ce,serialize:()=>Pe,serializeBackOrScreenOnControlMessage:()=>xe,serializeInjectTouchControlMessage:()=>Ye,serializeSetClipboardControlMessage:()=>Ae,setListDisplays:()=>$e,setListEncoders:()=>Ze});var Ds={...Ni(nt.Defaults,"bitRate","codecOptions","encoderName"),scid:void 0,videoCodec:"h264",videoBitRate:8e6,videoCodecOptions:void 0,videoEncoder:void 0,audio:!0,audioCodec:"opus",audioBitRate:128e3,audioCodecOptions:void 0,audioEncoder:void 0,listEncoders:!1,listDisplays:!1,sendCodecMeta:!0};var qe=class r{static NONE=new r(-1);static random(){return new r(Math.random()*2147483648|0)}value;constructor(e){this.value=e}toOptionValue(){if(!(this.value<0))return this.value.toString(16)}};var Xe=E({type:N(A.InjectTouch),action:N(),pointerId:ve,pointerX:h,pointerY:h,videoWidth:O,videoHeight:O,pressure:nt.UnsignedFloat,actionButton:h,buttons:h},{littleEndian:!1});function Ye(r){return Xe.serialize(r)}async function ot(r,e){let t=new Z(r),i=await t.readExactly(4),o=Mr(i,0);switch(o){case 0:return{type:"disabled"};case 1:return{type:"errored"}}if(e.sendCodecMeta){let s;switch(o){case Le.Raw.metadataValue:s=Le.Raw;break;case Le.Opus.metadataValue:s=Le.Opus;break;case Le.Aac.metadataValue:s=Le.Aac;break;case Le.Flac.metadataValue:s=Le.Flac;break;default:throw new Error(`Unknown audio codec metadata value: ${o}`)}return{type:"success",codec:s,stream:t.release()}}let n;switch(e.audioCodec){case"raw":n=Le.Raw;break;case"opus":n=Le.Opus;break;case"aac":n=Le.Aac;break;case"flac":n=Le.Flac;break;default:throw new Error(`Unknown audio codec metadata value: ${o}`)}return{type:"success",codec:n,stream:new W(async s=>{await s.enqueue(i);let c=t.release().getReader();for(;;){let{done:l,value:u}=await c.read();if(l)break;await s.enqueue(u)}})}}function Kn(r){let e=r.match(/^\s+--display=(\d+)\s+\(([^)]+)\)$/);if(e){let t={id:Number.parseInt(e[1],10)};return e[2]!=="size unknown"&&(t.resolution=e[2]),t}}var Ec=/^\s+--(video|audio)-codec=(\S+)\s+--\1-encoder='([^']+)'$/;function Wt(r){let e=r.match(Ec);return e?{type:e[1],name:e[3],codec:e[2]}:void 0}function Ls(r){switch(r){case"h264":return ue.H264;case"h265":return ue.H265;case"av1":return ue.AV1;default:throw new Error(`Unknown video codec: ${r}`)}}async function vc(r,e){let t=new Z(e),i;r.sendDeviceMeta&&(i=await nt.readString(t,64));let o,n,s;return r.sendCodecMeta?(o=await nt.readU32(t),n=await nt.readU32(t),s=await nt.readU32(t)):o=Ls(r.videoCodec),{stream:t.release(),metadata:{deviceName:i,codec:o,width:n,height:s}}}function Ke(r,e){return!r.sendDeviceMeta&&!r.sendCodecMeta?{stream:e,metadata:{codec:Ls(r.videoCodec)}}:vc(r,e)}function $e(r){r.listDisplays=!0}function Ze(r){r.listEncoders=!0}var Wi={};le(Wi,{AckClipboardDeviceMessage:()=>ke,AckClipboardHandler:()=>ae,BackOrScreenOnControlMessage:()=>ge,ClipboardDeviceMessage:()=>pe,ClipboardStream:()=>J,CodecOptions:()=>te,ControlMessageTypes:()=>xt,Crop:()=>re,Defaults:()=>Ns,EncoderRegex:()=>Be,InjectScrollControlMessage:()=>Ge,InjectTouchControlMessage:()=>Xe,InstanceId:()=>qe,MediaStreamRawPacket:()=>me,PointerId:()=>oe,PtsConfig:()=>fe,PtsKeyframe:()=>Oe,ScrollController:()=>Fe,SerializeOrder:()=>Ne,SetClipboardControlMessage:()=>ye,SignedFloat:()=>We,UnsignedFloat:()=>he,VideoOrientation:()=>we,createMediaStreamTransformer:()=>ze,createScrollController:()=>it,parseAudioStreamMetadata:()=>ot,parseDisplay:()=>Kn,parseEncoder:()=>Wt,parseVideoStreamMetadata:()=>Ke,readString:()=>_e,readU16:()=>se,readU32:()=>Ce,serialize:()=>Pe,serializeBackOrScreenOnControlMessage:()=>xe,serializeInjectTouchControlMessage:()=>Ye,serializeSetClipboardControlMessage:()=>Ae,setListDisplays:()=>$e,setListEncoders:()=>Ze});var Ns={...Hi.Defaults,video:!0,audioSource:"output"};var $n={...Wi.Defaults,videoSource:"display",displayId:0,cameraId:void 0,cameraSize:void 0,cameraFacing:void 0,cameraAr:void 0,cameraFps:void 0,cameraHighSpeed:!1,listCameras:!1,listCameraSizes:!1};function ut(r){let e=r.match(/^\s+--display-id=(\d+)\s+\(([^)]+)\)$/);if(e){let t={id:Number.parseInt(e[1],10)};return e[2]!=="size unknown"&&(t.resolution=e[2]),t}}var Gi={};le(Gi,{AckClipboardDeviceMessage:()=>ke,AckClipboardHandler:()=>ae,BackOrScreenOnControlMessage:()=>ge,ClipboardDeviceMessage:()=>pe,ClipboardStream:()=>J,CodecOptions:()=>te,ControlMessageTypes:()=>xt,Crop:()=>re,Defaults:()=>$n,EncoderRegex:()=>Be,InjectScrollControlMessage:()=>Ge,InjectTouchControlMessage:()=>Xe,InstanceId:()=>qe,MediaStreamRawPacket:()=>me,PointerId:()=>oe,PtsConfig:()=>fe,PtsKeyframe:()=>Oe,ScrollController:()=>Fe,SerializeOrder:()=>Ne,SetClipboardControlMessage:()=>ye,SignedFloat:()=>We,UnsignedFloat:()=>he,VideoOrientation:()=>we,createMediaStreamTransformer:()=>ze,createScrollController:()=>it,parseAudioStreamMetadata:()=>ot,parseDisplay:()=>ut,parseEncoder:()=>Wt,parseVideoStreamMetadata:()=>Ke,readString:()=>_e,readU16:()=>se,readU32:()=>Ce,serialize:()=>Pe,serializeBackOrScreenOnControlMessage:()=>xe,serializeInjectTouchControlMessage:()=>Ye,serializeSetClipboardControlMessage:()=>Ae,setListDisplays:()=>$e,setListEncoders:()=>Ze});var qi={};le(qi,{AckClipboardDeviceMessage:()=>ke,AckClipboardHandler:()=>ae,BackOrScreenOnControlMessage:()=>ge,ClipboardDeviceMessage:()=>pe,ClipboardStream:()=>J,CodecOptions:()=>te,ControlMessageTypes:()=>Zn,Crop:()=>re,Defaults:()=>$n,EncoderRegex:()=>Be,InjectScrollControlMessage:()=>Ge,InjectTouchControlMessage:()=>Xe,InstanceId:()=>qe,MediaStreamRawPacket:()=>me,PointerId:()=>oe,PtsConfig:()=>fe,PtsKeyframe:()=>Oe,ScrollController:()=>Fe,SerializeOrder:()=>Ne,SetClipboardControlMessage:()=>ye,SignedFloat:()=>We,UHidCreateControlMessage:()=>Qn,UHidOutputDeviceMessage:()=>It,UHidOutputStream:()=>pt,UnsignedFloat:()=>he,VideoOrientation:()=>we,createMediaStreamTransformer:()=>ze,createScrollController:()=>it,parseAudioStreamMetadata:()=>ot,parseDisplay:()=>ut,parseEncoder:()=>Wt,parseVideoStreamMetadata:()=>Ke,readString:()=>_e,readU16:()=>se,readU32:()=>Ce,serialize:()=>Pe,serializeBackOrScreenOnControlMessage:()=>xe,serializeInjectTouchControlMessage:()=>Ye,serializeSetClipboardControlMessage:()=>Ae,serializeUHidCreateControlMessage:()=>ks,setListDisplays:()=>$e,setListEncoders:()=>Ze});var Zn=[...Gi.ControlMessageTypes,A.UHidCreate,A.UHidInput,A.OpenHardKeyboardSettings];var Qn=E({type:N,id:O,data:q(O)},{littleEndian:!1});function ks(r){return Qn.serialize(r)}var It=E({id:O,data:q(O)},{littleEndian:!1}),pt=class extends W{#e;id=2;constructor(){let e;super(t=>{e=t}),this.#e=e}async parse(e,t){let i=await It.deserialize(t);await this.#e.enqueue(i)}close(){this.#e.close()}error(e){this.#e.error(e)}};var Vi={};le(Vi,{AckClipboardDeviceMessage:()=>ke,AckClipboardHandler:()=>ae,BackOrScreenOnControlMessage:()=>ge,ClipboardDeviceMessage:()=>pe,ClipboardStream:()=>J,CodecOptions:()=>te,ControlMessageTypes:()=>Zn,Crop:()=>re,Defaults:()=>Jn,EncoderRegex:()=>Be,InjectScrollControlMessage:()=>Ge,InjectTouchControlMessage:()=>Xe,InstanceId:()=>qe,MediaStreamRawPacket:()=>me,PointerId:()=>oe,PtsConfig:()=>fe,PtsKeyframe:()=>Oe,ScrollController:()=>Fe,SerializeOrder:()=>Ne,SetClipboardControlMessage:()=>ye,SignedFloat:()=>We,UHidCreateControlMessage:()=>Qn,UHidOutputDeviceMessage:()=>It,UHidOutputStream:()=>pt,UnsignedFloat:()=>he,VideoOrientation:()=>we,createMediaStreamTransformer:()=>ze,createScrollController:()=>it,parseAudioStreamMetadata:()=>ot,parseDisplay:()=>ut,parseEncoder:()=>Wt,parseVideoStreamMetadata:()=>Ke,readString:()=>_e,readU16:()=>se,readU32:()=>Ce,serialize:()=>Pe,serializeBackOrScreenOnControlMessage:()=>xe,serializeInjectTouchControlMessage:()=>Ye,serializeSetClipboardControlMessage:()=>Ae,serializeUHidCreateControlMessage:()=>ks,setListDisplays:()=>$e,setListEncoders:()=>Ze});var Jn={...qi.Defaults,audioDup:!1};var or={};le(or,{AckClipboardDeviceMessage:()=>ke,AckClipboardHandler:()=>ae,BackOrScreenOnControlMessage:()=>ge,ClipboardDeviceMessage:()=>pe,ClipboardStream:()=>J,CodecOptions:()=>te,ControlMessageTypes:()=>Us,Crop:()=>re,Defaults:()=>Jn,EncoderRegex:()=>Be,InjectScrollControlMessage:()=>Ge,InjectTouchControlMessage:()=>Xe,InstanceId:()=>qe,MediaStreamRawPacket:()=>me,PointerId:()=>oe,PtsConfig:()=>fe,PtsKeyframe:()=>Oe,ScrollController:()=>Fe,SerializeOrder:()=>Ne,SetClipboardControlMessage:()=>ye,SignedFloat:()=>We,UHidCreateControlMessage:()=>ji,UHidOutputDeviceMessage:()=>It,UHidOutputStream:()=>pt,UnsignedFloat:()=>he,VideoOrientation:()=>we,createMediaStreamTransformer:()=>ze,createScrollController:()=>it,parseAudioStreamMetadata:()=>ot,parseDisplay:()=>ut,parseEncoder:()=>Wt,parseVideoStreamMetadata:()=>Ke,readString:()=>_e,readU16:()=>se,readU32:()=>Ce,serialize:()=>Pe,serializeBackOrScreenOnControlMessage:()=>xe,serializeInjectTouchControlMessage:()=>Ye,serializeSetClipboardControlMessage:()=>Ae,serializeUHidCreateControlMessage:()=>eo,setListDisplays:()=>$e,setListEncoders:()=>Ze});var Us=(()=>{let r=Vi.ControlMessageTypes.slice();return r.splice(14,0,A.UHidDestroy),r})();var ji=E({type:N,id:O,name:X(N),data:q(O)},{littleEndian:!1});function eo(r){return ji.serialize(r)}var Xi={};le(Xi,{AckClipboardDeviceMessage:()=>ke,AckClipboardHandler:()=>ae,BackOrScreenOnControlMessage:()=>ge,CaptureOrientation:()=>qt,ClipboardDeviceMessage:()=>pe,ClipboardStream:()=>J,CodecOptions:()=>te,ControlMessageTypes:()=>sr,Crop:()=>re,Defaults:()=>Ms,EncoderRegex:()=>Be,InjectScrollControlMessage:()=>Ge,InjectTouchControlMessage:()=>Xe,InstanceId:()=>qe,LockOrientation:()=>yt,MediaStreamRawPacket:()=>me,NewDisplay:()=>Vt,Orientation:()=>Gt,PointerId:()=>oe,PtsConfig:()=>fe,PtsKeyframe:()=>Oe,ScrollController:()=>Fe,SerializeOrder:()=>Ne,SetClipboardControlMessage:()=>ye,SignedFloat:()=>We,UHidCreateControlMessage:()=>ji,UHidOutputDeviceMessage:()=>It,UHidOutputStream:()=>pt,UnsignedFloat:()=>he,VideoOrientation:()=>we,createMediaStreamTransformer:()=>ze,createScrollController:()=>it,parseAudioStreamMetadata:()=>ot,parseDisplay:()=>ut,parseEncoder:()=>ar,parseVideoStreamMetadata:()=>Ke,readString:()=>_e,readU16:()=>se,readU32:()=>Ce,serialize:()=>Pe,serializeBackOrScreenOnControlMessage:()=>xe,serializeInjectTouchControlMessage:()=>Ye,serializeSetClipboardControlMessage:()=>Ae,serializeUHidCreateControlMessage:()=>eo,setListDisplays:()=>$e,setListEncoders:()=>Ze});var sr=[...or.ControlMessageTypes,A.StartApp,A.ResetVideo];var Ms={...Ni(or.Defaults,"lockVideoOrientation"),captureOrientation:void 0,angle:0,screenOffTimeout:void 0,listApps:!1,newDisplay:void 0,vdSystemDecorations:!0};var yt={Unlocked:0,LockedInitial:1,LockedValue:2},Gt={Orient0:0,Orient90:90,Orient180:180,Orient270:270},qt=class r{static Unlocked=new r(yt.Unlocked,Gt.Orient0,!1);lock;orientation;flip;constructor(e,t,i=!1){this.lock=e,this.orientation=t,this.flip=i}toOptionValue(){if(!(this.lock===yt.Unlocked&&this.orientation===Gt.Orient0&&!this.flip))return this.lock===yt.LockedInitial?"@":(this.lock===yt.LockedValue?"@":"")+(this.flip?"flip":"")+this.orientation}},Vt=class r{static Default=new r;width;height;dpi;constructor(e,t,i){if(e!==void 0){if(t===void 0){this.dpi=e;return}this.width=e,this.height=t,this.dpi=i}}toOptionValue(){return this.width===void 0&&this.height===void 0&&this.dpi===void 0?"":this.width===void 0?`/${this.dpi}`:this.dpi===void 0?`${this.width}x${this.height}`:`${this.width}x${this.height}/${this.dpi}`}};var Sc=/^\s+--(video|audio)-codec=(\S+)\s+--\1-encoder=(\S+)(?:\s*\((sw|hw|hybrid)\))?(?:\s*\[vendor\])?(?:\s*\(alias for (\S+)\))?$/;function Tc(r){switch(r){case"sw":return"software";case"hw":return"hardware";case"hybrid":return"hybrid";default:throw new Error(`Unknown hardware type: ${r}`)}}function ar(r){let e=r.match(Sc);return e?{type:e[1],name:e[3],codec:e[2],hardwareType:e[4]?Tc(e[4]):void 0,vendor:!!e[5],aliasFor:e[6]}:void 0}var Yi={};le(Yi,{AckClipboardDeviceMessage:()=>ke,AckClipboardHandler:()=>ae,BackOrScreenOnControlMessage:()=>ge,CaptureOrientation:()=>qt,ClipboardDeviceMessage:()=>pe,ClipboardStream:()=>J,CodecOptions:()=>te,ControlMessageTypes:()=>sr,Crop:()=>re,Defaults:()=>Bs,EncoderRegex:()=>Be,InjectScrollControlMessage:()=>Ge,InjectTouchControlMessage:()=>Xe,InstanceId:()=>qe,LockOrientation:()=>yt,MediaStreamRawPacket:()=>me,NewDisplay:()=>Vt,Orientation:()=>Gt,PointerId:()=>oe,PtsConfig:()=>fe,PtsKeyframe:()=>Oe,ScrollController:()=>Fe,SerializeOrder:()=>Ne,SetClipboardControlMessage:()=>ye,SignedFloat:()=>We,UHidCreateControlMessage:()=>Cr,UHidOutputDeviceMessage:()=>It,UHidOutputStream:()=>pt,UnsignedFloat:()=>he,VideoOrientation:()=>we,createMediaStreamTransformer:()=>ze,createScrollController:()=>it,parseAudioStreamMetadata:()=>ot,parseDisplay:()=>ut,parseEncoder:()=>ar,parseVideoStreamMetadata:()=>Ke,readString:()=>_e,readU16:()=>se,readU32:()=>Ce,serialize:()=>Pe,serializeBackOrScreenOnControlMessage:()=>xe,serializeInjectTouchControlMessage:()=>Ye,serializeSetClipboardControlMessage:()=>Ae,serializeUHidCreateControlMessage:()=>Ar,setListDisplays:()=>$e,setListEncoders:()=>Ze});var Bs={...Xi.Defaults,vdDestroyContent:!1};var Cr=E({type:N,id:O,vendorId:O,productId:O,name:X(N),data:q(O)},{littleEndian:!1});function Ar(r){return Cr.serialize(r)}var Ki={};le(Ki,{AckClipboardDeviceMessage:()=>ke,AckClipboardHandler:()=>ae,BackOrScreenOnControlMessage:()=>ge,CaptureOrientation:()=>qt,ClipboardDeviceMessage:()=>pe,ClipboardStream:()=>J,CodecOptions:()=>te,ControlMessageTypes:()=>sr,Crop:()=>re,Defaults:()=>cr,EncoderRegex:()=>Be,InjectScrollControlMessage:()=>Ge,InjectTouchControlMessage:()=>Xe,InstanceId:()=>qe,LockOrientation:()=>yt,MediaStreamRawPacket:()=>me,NewDisplay:()=>Vt,Orientation:()=>Gt,PointerId:()=>oe,PtsConfig:()=>fe,PtsKeyframe:()=>Oe,ScrollController:()=>Fe,SerializeOrder:()=>Ne,SetClipboardControlMessage:()=>ye,SignedFloat:()=>We,UHidCreateControlMessage:()=>Cr,UHidOutputDeviceMessage:()=>It,UHidOutputStream:()=>pt,UnsignedFloat:()=>he,VideoOrientation:()=>we,createMediaStreamTransformer:()=>ze,createScrollController:()=>it,parseAudioStreamMetadata:()=>ot,parseDisplay:()=>ut,parseEncoder:()=>ar,parseVideoStreamMetadata:()=>Ke,readString:()=>_e,readU16:()=>se,readU32:()=>Ce,serialize:()=>Pe,serializeBackOrScreenOnControlMessage:()=>xe,serializeInjectTouchControlMessage:()=>Ye,serializeSetClipboardControlMessage:()=>Ae,serializeUHidCreateControlMessage:()=>Ar,setListDisplays:()=>$e,setListEncoders:()=>Ze});var cr={...Yi.Defaults,displayImePolicy:void 0};var $i=class{serializeScrollMessage(e){return e={...e,scrollX:e.scrollX/16,scrollY:e.scrollY/16},Ki.InjectScrollControlMessage.serialize(e)}};function to(){return new $i}var Pr=class{static Defaults=cr;value;get controlMessageTypes(){return sr}#e;get clipboard(){return this.#e}#t;#r;get uHidOutput(){return this.#r}#i=new Ai;get deviceMessageParsers(){return this.#i}constructor(e){this.value={...cr,...e},this.value.videoSource==="camera"&&(this.value.control=!1),this.value.audioDup&&(this.value.audioSource="playback"),this.value.control&&(this.value.clipboardAutosync&&(this.#e=this.#i.add(new J),this.#t=this.#i.add(new ae)),this.#r=this.#i.add(new pt))}serialize(){return Pe(this.value,cr)}setListDisplays(){$e(this.value)}parseDisplay(e){return ut(e)}setListEncoders(){Ze(this.value)}parseEncoder(e){return ar(e)}parseVideoStreamMetadata(e){return Ke(this.value,e)}parseAudioStreamMetadata(e){return ot(e,this.value)}createMediaStreamTransformer(){return ze(this.value)}serializeInjectTouchControlMessage(e){return Ye(e)}serializeBackOrScreenOnControlMessage(e){return xe(e)}serializeSetClipboardControlMessage(e){return this.#t.serializeSetClipboardControlMessage(e)}createScrollController(){return to()}serializeUHidCreateControlMessage(e){return Ar(e)}};var mw={Level2:1,Level21:2,Level22:4,Level23:8,Level3:16,Level31:32,Level32:64,Level33:128,Level4:256,Level41:512,Level42:1024,Level43:2048,Level5:4096,Level51:8192,Level52:16384,Level53:32768,Level6:65536,Level61:1<<17,Level62:1<<18,Level63:1<<19,Level7:1<<20,Level71:1<<21,Level72:1<<22,Level73:1<<23},ro=class{#e;#t;#r=0;#i=7;get byteAligned(){return this.#i===7}get ended(){return this.#r>=this.#e.length}constructor(e){this.#e=e,this.#t=e[0]}f1(){let e=this.#t>>this.#i;return this.#i-=1,this.#i<0&&(this.#r+=1,this.#i=7,this.#t=this.#e[this.#r]),e&1}f(e){let t=0;for(;e>0;e-=1)t<<=1,t|=this.f1();return t}skip(e){if(e<=this.#i+1){this.#r+=1,this.#i=7,this.#t=this.#e[this.#r];return}e-=this.#i+1,this.#r+=1;let t=e/8|0;t>0&&(this.#r+=t,e-=t*8),this.#i=7-e,this.#t=this.#e[this.#r]}readBytes(e){if(!this.byteAligned)throw new Error("Bytes must be byte-aligned");let t=this.#e.subarray(this.#r,this.#r+e);return this.#r+=e,this.#t=this.#e[this.#r],t}getPosition(){return[this.#r,this.#i]}setPosition([e,t]){this.#r=e,this.#i=t,this.#t=this.#e[e]}},Cc={SequenceHeader:1,TemporalDelimiter:2,FrameHeader:3,TileGroup:4,Metadata:5,Frame:6,RedundantFrameHeader:7,TileList:8,Padding:15},Ac={Bt709:1,Unspecified:2,Bt470M:4,Bt470BG:5,Bt601:6,Smpte240:7,GenericFilm:8,Bt2020:9,Xyz:10,Smpte431:11,Smpte432:12,Ebu3213:22},Pc={Bt709:1,Unspecified:2,Bt470M:4,Bt470BG:5,Bt601:6,Smpte240:7,Linear:8,Log100:9,Log100Sqrt10:10,Iec61966:11,Bt1361:12,Srgb:13,Bt2020Ten:14,Bt2020Twelve:15,Smpte2084:16,Smpte428:17,Hlg:18},Ic={Identity:0,Bt709:1,Unspecified:2,Fcc:4,Bt470BG:5,Bt601:6,Smpte240:7,YCgCo:8,Bt2020Ncl:9,Bt2020Cl:10,Smpte2085:11,ChromatNcl:12,ChromatCl:13,ICtCp:14},bt=class r extends ro{static ObuType=Cc;static ColorPrimaries=Ac;static TransferCharacteristics=Pc;static MatrixCoefficients=Ic;#e=0;uvlc(){let e=0;for(;!this.f1();)e+=1;return e>=32?2**32-1:this.f(e)+(1<<e>>>0)-1}leb128(){if(!this.byteAligned)throw new Error("LEB128 must be byte-aligned");let e=0n;this.#e=0;for(let t=0n;t<8n;t+=1n){let i=this.f(8);if(e|=BigInt(i&127)<<7n*t,this.#e+=1,(i&128)==0)break}return e}*annexBBitstream(){for(;!this.ended;){let e=this.leb128();yield*this.temporalUnit(e)}}*temporalUnit(e){for(;e>0;){let t=this.leb128();e-=BigInt(this.#e),yield*this.frameUnit(t),e-=t}}*frameUnit(e){for(;e>0;){let t=this.leb128();e-=BigInt(this.#e);let i=this.openBitstreamUnit(t);i&&(yield i),e-=t}}#t=0;openBitstreamUnit(e){let t=this.obuHeader(),i;if(t.obu_has_size_field)i=this.leb128();else if(e!==void 0)i=e-1n-(t.obu_extension_flag?1n:0n);else throw new Error("obu_has_size_field must be true");let o=this.getPosition();if(t.obu_type!==r.ObuType.SequenceHeader&&t.obu_type!==r.ObuType.TemporalDelimiter&&this.#t!==0&&t.obu_extension_header){let c=!!(this.#t&1<<t.obu_extension_header.temporal_id),l=!!(this.#t&1<<t.obu_extension_header.spatial_id+8);if(!c||!l){this.skip(Number(i));return}}let n;switch(t.obu_type){case r.ObuType.SequenceHeader:n=this.sequenceHeaderObu();break}let s=this.getPosition(),a=(s[0]-o[0])*8+(o[1]-s[1]);return i>0&&this.skip(Number(i)*8-a),{obu_header:t,obu_size:i,sequence_header_obu:n}}obuHeader(){if(!!this.f1())throw new Error("Invalid data");let t=this.f(4),i=!!this.f1(),o=!!this.f1();this.f1();let n;return i&&(n=this.obuExtensionHeader()),{obu_type:t,obu_extension_flag:i,obu_has_size_field:o,obu_extension_header:n}}obuExtensionHeader(){let e=this.f(3),t=this.f(2);return this.skip(3),{temporal_id:e,spatial_id:t}}static SelectScreenContentTools=2;static SelectIntegerMv=2;sequenceHeaderObu(){let e=this.f(3),t=!!this.f1(),i=!!this.f1(),o=!1,n,s=!1,a,c=!1,l=0,u=[],m=[],p=[],d=[],f=[],g,b;if(i)u[0]=0,m[0]=this.f(5),p[0]=0,d[0]=!1,f[0]=!1;else{o=!!this.f1(),o&&(n=this.timingInfo(),s=!!this.f1(),s&&(a=this.decoderModelInfo(),g=[])),c=!!this.f1(),c&&(b=[]),l=this.f(5);for(let $=0;$<=l;$+=1)u[$]=this.f(12),m[$]=this.f(5),m[$]>7?p[$]=this.f1():p[$]=0,s?(d[$]=!!this.f1(),d[$]&&(g[$]=this.operatingParametersInfo(a))):d[$]=!1,c&&(f[$]=!!this.f1(),f[$]&&(b[$]=this.f(4)))}let x=this.chooseOperatingPoint();this.#t=u[x];let w=this.f(4),v=this.f(4),R=this.f(w+1),k=this.f(v+1),L=!1,P,I;i||(L=!!this.f1(),L&&(P=this.f(4),I=this.f(3)));let y=!!this.f1(),T=!!this.f1(),_=!!this.f1(),ee=!1,Y=!1,G=!1,be=!1,K=!1,ht=!1,S=!1,C=!1,D=r.SelectScreenContentTools,M=!1,z=r.SelectIntegerMv,ce;i||(ee=!!this.f1(),Y=!!this.f1(),G=!!this.f1(),be=!!this.f1(),K=!!this.f1(),K&&(ht=!!this.f1(),S=!!this.f1()),C=!!this.f1(),C||(D=this.f1()),D>0&&(M=!!this.f1(),M||(z=this.f1())),K&&(ce=this.f(3)));let Ie=!!this.f1(),Ee=!!this.f1(),st=!!this.f1(),He=this.colorConfig(e),Ve=!!this.f1();return{seq_profile:e,still_picture:t,reduced_still_picture_header:i,timing_info_present_flag:o,timing_info:n,decoder_model_info_present_flag:s,decoder_model_info:a,initial_display_delay_present_flag:c,initial_display_delay_minus_1:b,operating_points_cnt_minus_1:l,operating_point_idc:u,seq_level_idx:m,seq_tier:p,decoder_model_present_for_this_op:d,operating_parameters_info:g,initial_display_delay_present_for_this_op:f,frame_width_bits_minus_1:w,frame_height_bits_minus_1:v,max_frame_width_minus_1:R,max_frame_height_minus_1:k,frame_id_numbers_present_flag:L,delta_frame_id_length_minus_2:P,additional_frame_id_length_minus_1:I,use_128x128_superblock:y,enable_filter_intra:T,enable_intra_edge_filter:_,enable_interintra_compound:ee,enable_masked_compound:Y,enable_warped_motion:G,enable_dual_filter:be,enable_order_hint:K,enable_jnt_comp:ht,enable_ref_frame_mvs:S,seq_choose_screen_content_tools:C,seq_force_screen_content_tools:D,seq_choose_integer_mv:M,seq_force_integer_mv:z,order_hint_bits_minus_1:ce,enable_superres:Ie,enable_cdef:Ee,enable_restoration:st,color_config:He,film_grain_params_present:Ve}}searchSequenceHeaderObu(){for(;!this.ended;){let e=this.openBitstreamUnit();if(e&&e.sequence_header_obu)return e.sequence_header_obu}}timingInfo(){let e=this.f(32),t=this.f(32),i=!!this.f1(),o;return i&&(o=this.uvlc()),{num_units_in_display_tick:e,time_scale:t,equal_picture_interval:i,num_ticks_per_picture_minus_1:o}}decoderModelInfo(){let e=this.f(5),t=this.f(32),i=this.f(5),o=this.f(5);return{buffer_delay_length_minus_1:e,num_units_in_decoding_tick:t,buffer_removal_time_length_minus_1:i,frame_presentation_time_length_minus_1:o}}operatingParametersInfo(e){let t=e.buffer_delay_length_minus_1+1,i=this.f(t),o=this.f(t),n=!!this.f1();return{decoder_buffer_delay:i,encoder_buffer_delay:o,low_delay_mode_flag:n}}chooseOperatingPoint(){return 0}colorConfig(e){let t=!!this.f1(),i=!1,o=8;e===2&&t?(i=!!this.f1(),o=i?12:10):e<=2&&(o=t?10:8);let n=!1;e===1&&(n=!!this.f1());let s=!!this.f1(),a=r.ColorPrimaries.Unspecified,c=r.TransferCharacteristics.Unspecified,l=r.MatrixCoefficients.Unspecified;s&&(a=this.f(8),c=this.f(8),l=this.f(8));let u=!1,m,p,d=0,f=!1;if(n)u=!!this.f1(),m=!0,p=!0;else{if(a===r.ColorPrimaries.Bt709&&c===r.TransferCharacteristics.Srgb&&l===r.MatrixCoefficients.Identity)u=!0,m=!1,p=!1;else{switch(u=!!this.f1(),e){case 0:m=!0,p=!0;break;case 1:m=!1,p=!1;break;default:o==12?(m=!!this.f1(),m?p=!!this.f1():p=!1):(m=!0,p=!1);break}m&&p&&(d=this.f(2))}f=!!this.f1()}return{high_bitdepth:t,twelve_bit:i,BitDepth:o,mono_chrome:n,color_description_present_flag:s,color_primaries:a,transfer_characteristics:c,matrix_coefficients:l,color_range:u,subsampling_x:m,subsampling_y:p,chroma_sample_position:d,separate_uv_delta_q:f}}};function*Zi(r){let e=-1,t=0,i=!1;for(let o=0;o<r.length;o+=1){let n=r[o];if(i){if(n>3)throw new Error("Invalid data");i=!1;continue}if(n===0){t+=1;continue}let s=t;if(t=0,e===-1){if(s>=2&&n===1){e=o+1;continue}throw new Error("Invalid data")}if(!(s<2)){if(n===1){yield r.subarray(e,o-s),e=o+1;continue}if(s>2)throw new Error("Invalid data");switch(n){case 2:throw new Error("Invalid data");case 3:i=!0;break;default:break}}}if(i)throw new Error("Invalid data");yield r.subarray(e,r.length)}var Rt=class{#e;#t;#r;#i=0;#n=0;#o=7;#c=0;get byteLength(){return this.#t}get stopBitIndex(){return this.#r}get bytePosition(){return this.#n}get bitPosition(){return this.#o}get ended(){return this.#n>=this.#t&&this.#o<=this.#r}constructor(e){this.#e=e;for(let t=e.length-1;t>=0;t-=1){if(this.#e[t]===0)continue;let i=e[t];for(let o=0;o<8;o+=1)if((i>>o&1)===1){this.#t=t,this.#r=o,this.#a();return}}throw new Error("Stop bit not found")}#a(){if(this.#c=this.#e[this.#n],this.#i===2&&this.#c===3){this.#i=0,this.#n+=1,this.#a();return}this.#c===0?this.#i+=1:this.#i=0}next(){if(this.ended)throw new Error("Bit index out of bounds");let e=this.#c>>this.#o&1;return this.#o-=1,this.#o<0&&(this.#n+=1,this.#o=7,this.#a()),e}read(e){if(e>32)throw new Error("Read length too large");let t=0;for(let i=0;i<e;i+=1)t=t<<1|this.next();return t}#s(){if(this.#n>=this.#t&&this.#o<this.#r)throw new Error("Bit index out of bounds")}skip(e){if(e<=this.#o+1){this.#o-=e,this.#s();return}for(e-=this.#o+1,this.#n+=1,this.#o=7,this.#a(),this.#s();e>=8;e-=8)this.#n+=1,this.#a(),this.#s();this.#o=7-e,this.#s()}decodeExponentialGolombNumber(){let e=0;for(;this.next()===0;)e+=1;return e===0?0:(1<<e|this.read(e))-1}#l(){return{zeroCount:this.#i,bytePosition:this.#n,bitPosition:this.#o,byte:this.#c}}#d(e){this.#i=e.zeroCount,this.#n=e.bytePosition,this.#o=e.bitPosition,this.#c=e.byte}peek(e){let t=this.#l(),i=this.read(e);return this.#d(t),i}readBytes(e){let t=new Uint8Array(e);for(let i=0;i<e;i+=1)t[i]=this.read(8);return t}peekBytes(e){let t=this.#l(),i=this.readBytes(e);return this.#d(t),i}};var Os={Baseline:1,Main:2,Extended:4,High:8,High10:16,High422:32,High444:64,ConstrainedBaseline:65536,ConstrainedHigh:1<<19},zs={Level1:1,Level1b:2,Level11:4,Level12:8,Level13:16,Level2:32,Level21:64,Level22:128,Level3:256,Level31:512,Level32:1024,Level4:2048,Level41:4096,Level42:8192,Level5:16384,Level51:32768,Level52:65536,Level6:1<<17,Level61:1<<18,Level62:1<<19};function Rc(r){let e=new Rt(r);if(e.next()!==0)throw new Error("Invalid data");let t=e.read(2);if(e.read(5)!==7)throw new Error("Invalid data");if(t===0)throw new Error("Invalid data");let o=e.read(8),n=e.peek(8),s=!!e.next(),a=!!e.next(),c=!!e.next(),l=!!e.next(),u=!!e.next(),m=!!e.next();if(e.read(2)!==0)throw new Error("Invalid data");let p=e.read(8),d=e.decodeExponentialGolombNumber();if(o===100||o===110||o===122||o===244||o===44||o===83||o===86||o===118||o===128||o===138||o===139||o===134){let I=e.decodeExponentialGolombNumber();if(I===3&&e.next(),e.decodeExponentialGolombNumber(),e.decodeExponentialGolombNumber(),e.next(),!!e.next()){let T=[];for(let _=0;_<(I!==3?8:12);_+=1)T[_]=!!e.next(),T[_]&&_<6}}e.decodeExponentialGolombNumber();let f=e.decodeExponentialGolombNumber();if(f===0)e.decodeExponentialGolombNumber();else if(f===1){e.next(),e.decodeExponentialGolombNumber(),e.decodeExponentialGolombNumber();let I=e.decodeExponentialGolombNumber(),y=[];for(let T=0;T<I;T+=1)y[T]=e.decodeExponentialGolombNumber()}e.decodeExponentialGolombNumber(),e.next();let g=e.decodeExponentialGolombNumber(),b=e.decodeExponentialGolombNumber(),x=e.next();x||e.next(),e.next();let w=!!e.next(),v,R,k,L;w?(v=e.decodeExponentialGolombNumber(),R=e.decodeExponentialGolombNumber(),k=e.decodeExponentialGolombNumber(),L=e.decodeExponentialGolombNumber()):(v=0,R=0,k=0,L=0);let P=!!e.next();return{profile_idc:o,constraint_set:n,constraint_set0_flag:s,constraint_set1_flag:a,constraint_set2_flag:c,constraint_set3_flag:l,constraint_set4_flag:u,constraint_set5_flag:m,level_idc:p,seq_parameter_set_id:d,pic_width_in_mbs_minus1:g,pic_height_in_map_units_minus1:b,frame_mbs_only_flag:x,frame_cropping_flag:w,frame_crop_left_offset:v,frame_crop_right_offset:R,frame_crop_top_offset:k,frame_crop_bottom_offset:L}}function Dc(r){let e,t;for(let i of Zi(r))switch(i[0]&31){case 7:if(e=i,t)return{sequenceParameterSet:e,pictureParameterSet:t};break;case 8:if(t=i,e)return{sequenceParameterSet:e,pictureParameterSet:t};break;default:break}throw new Error("Invalid data")}function lr(r){let{sequenceParameterSet:e,pictureParameterSet:t}=Dc(r),{profile_idc:i,constraint_set:o,level_idc:n,pic_width_in_mbs_minus1:s,pic_height_in_map_units_minus1:a,frame_mbs_only_flag:c,frame_crop_left_offset:l,frame_crop_right_offset:u,frame_crop_top_offset:m,frame_crop_bottom_offset:p}=Rc(e),d=(s+1)*16,f=(a+1)*(2-c)*16,g=l*2,b=u*2,x=m*2,w=p*2,v=d-g-b,R=f-x-w;return{pictureParameterSet:t,sequenceParameterSet:e,profileIndex:i,constraintSet:o,levelIndex:n,encodedWidth:d,encodedHeight:f,cropLeft:g,cropRight:b,cropTop:x,cropBottom:w,croppedWidth:v,croppedHeight:R}}var yw={MainTierLevel1:1,HighTierLevel1:2,MainTierLevel2:4,HighTierLevel2:8,MainTierLevel21:16,HighTierLevel21:32,MainTierLevel3:64,HighTierLevel3:128,MainTierLevel31:256,HighTierLevel31:512,MainTierLevel4:1024,HighTierLevel4:2048,MainTierLevel41:4096,HighTierLevel41:8192,MainTierLevel5:16384,HighTierLevel5:32768,MainTierLevel51:65536,HighTierLevel51:1<<17,MainTierLevel52:1<<18,HighTierLevel52:1<<19,MainTierLevel6:1<<20,HighTierLevel6:1<<21,MainTierLevel61:1<<22,HighTierLevel61:1<<23,MainTierLevel62:1<<24,HighTierLevel62:1<<25};function Lc(r){switch(r){case 0:case 3:return 1;case 1:case 2:return 2;default:throw new Error("Invalid chroma_format_idc")}}function Nc(r){switch(r){case 0:case 2:case 3:return 1;case 1:return 2;default:throw new Error("Invalid chroma_format_idc")}}function kc(r){let e=new Rt(r);if(e.next()!==0)throw new Error("Invalid NALU header");let t=e.read(6),i=e.read(6),o=e.read(3);return{nal_unit_type:t,nuh_layer_id:i,nuh_temporal_id_plus1:o}}function Uc(r){let e=new Rt(r),t=e.read(4),i=!!e.next(),o=!!e.next(),n=e.read(6),s=e.read(3),a=!!e.next();e.skip(16);let c=Gs(e,!0,s),l=!!e.next(),u=[],m=[],p=[];for(let T=l?0:s;T<=s;T+=1)u[T]=e.decodeExponentialGolombNumber(),m[T]=e.decodeExponentialGolombNumber(),p[T]=e.decodeExponentialGolombNumber();let d=e.read(6),f=e.decodeExponentialGolombNumber(),g=[];for(let T=1;T<=f;T+=1){g[T]=[];for(let _=0;_<=d;_+=1)g[T][_]=!!e.next()}let b=!!e.next(),x,w,v,R,k,L,P,I;if(b){x=e.read(32),w=e.read(32),v=!!e.next(),v&&(R=e.decodeExponentialGolombNumber()),k=e.decodeExponentialGolombNumber(),L=[],P=[!0],I=[];for(let T=0;T<k;T+=1)L[T]=e.decodeExponentialGolombNumber(),T>0&&(P[T]=!!e.next()),I[T]=qs(e,P[T],s)}let y=!!e.next();return{vps_video_parameter_set_id:t,vps_base_layer_internal_flag:i,vps_base_layer_available_flag:o,vps_max_layers_minus1:n,vps_max_sub_layers_minus1:s,vps_temporal_id_nesting_flag:a,profileTierLevel:c,vps_sub_layer_ordering_info_present_flag:l,vps_max_dec_pic_buffering_minus1:u,vps_max_num_reorder_pics:m,vps_max_latency_increase_plus1:p,vps_max_layer_id:d,vps_num_layer_sets_minus1:f,layer_id_included_flag:g,vps_timing_info_present_flag:b,vps_num_units_in_tick:x,vps_time_scale:w,vps_poc_proportional_to_timing_flag:v,vps_num_ticks_poc_diff_one_minus1:R,vps_num_hrd_parameters:k,hrd_layer_set_idx:L,cprms_present_flag:P,hrdParameters:I,vps_extension_flag:y}}function Mc(r){let e=new Rt(r),t=e.read(4),i=e.read(3),o=!!e.next(),n=Gs(e,!0,i),s=e.decodeExponentialGolombNumber(),a=e.decodeExponentialGolombNumber(),c;a===3&&(c=!!e.next());let l=e.decodeExponentialGolombNumber(),u=e.decodeExponentialGolombNumber(),m=!!e.next(),p,d,f,g;m&&(p=e.decodeExponentialGolombNumber(),d=e.decodeExponentialGolombNumber(),f=e.decodeExponentialGolombNumber(),g=e.decodeExponentialGolombNumber());let b=e.decodeExponentialGolombNumber(),x=e.decodeExponentialGolombNumber(),w=e.decodeExponentialGolombNumber(),v=[],R=[],k=[],L=!!e.next();for(let ie=L?0:i;ie<=i;ie+=1)v[ie]=e.decodeExponentialGolombNumber(),R[ie]=e.decodeExponentialGolombNumber(),k[ie]=e.decodeExponentialGolombNumber();let P=e.decodeExponentialGolombNumber(),I=e.decodeExponentialGolombNumber(),y=e.decodeExponentialGolombNumber(),T=e.decodeExponentialGolombNumber(),_=e.decodeExponentialGolombNumber(),ee=e.decodeExponentialGolombNumber(),Y=!!e.next(),G,be;Y&&(G=!!e.next(),G&&(be=Bc(e)));let K=!!e.next(),ht=!!e.next(),S=!!e.next(),C,D,M,z,ce;S&&(C=e.read(4),D=e.read(4),M=e.decodeExponentialGolombNumber(),z=e.decodeExponentialGolombNumber(),ce=!!e.next());let Ie=e.decodeExponentialGolombNumber(),Ee=[];for(let ie=0;ie<Ie;ie+=1)Ee[ie]=Oc(e,ie,Ie,Ee);let st=!!e.next(),He,Ve,$;if(st){He=e.decodeExponentialGolombNumber(),Ve=[],$=[];for(let ie=0;ie<He;ie+=1)Ve[ie]=e.read(w+4),$[ie]=!!e.next()}let ma=!!e.next(),fa=!!e.next(),ho=!!e.next(),mo;ho&&(mo=Fc(e,i));let fo=!!e.next(),mn,fn,_n,gn,xn;if(fo&&(mn=!!e.next(),fn=!!e.next(),_n=!!e.next(),gn=!!e.next(),xn=e.read(4)),mn)throw new Error("Not implemented");let _o;fn&&(_o=Wc(e));let go;if(_n&&(go=Gc(e)),gn)throw new Error("Not implemented");let wn;if(xn){wn=[];let ie=0;for(;!e.ended;)wn[ie]=!!e.next(),ie+=1}return{sps_video_parameter_set_id:t,sps_max_sub_layers_minus1:i,sps_temporal_id_nesting_flag:o,profileTierLevel:n,sps_seq_parameter_set_id:s,chroma_format_idc:a,separate_colour_plane_flag:c,pic_width_in_luma_samples:l,pic_height_in_luma_samples:u,conformance_window_flag:m,conf_win_left_offset:p,conf_win_right_offset:d,conf_win_top_offset:f,conf_win_bottom_offset:g,bit_depth_luma_minus8:b,bit_depth_chroma_minus8:x,log2_max_pic_order_cnt_lsb_minus4:w,sps_sub_layer_ordering_info_present_flag:L,sps_max_dec_pic_buffering_minus1:v,sps_max_num_reorder_pics:R,sps_max_latency_increase_plus1:k,log2_min_luma_coding_block_size_minus3:P,log2_diff_max_min_luma_coding_block_size:I,log2_min_luma_transform_block_size_minus2:y,log2_diff_max_min_luma_transform_block_size:T,max_transform_hierarchy_depth_inter:_,max_transform_hierarchy_depth_intra:ee,scaling_list_enabled_flag:Y,sps_scaling_list_data_present_flag:G,scalingListData:be,amp_enabled_flag:K,sample_adaptive_offset_enabled_flag:ht,pcm_enabled_flag:S,pcm_sample_bit_depth_luma_minus1:C,pcm_sample_bit_depth_chroma_minus1:D,log2_min_pcm_luma_coding_block_size_minus3:M,log2_diff_max_min_pcm_luma_coding_block_size:z,pcm_loop_filter_disabled_flag:ce,num_short_term_ref_pic_sets:Ie,shortTermRefPicSets:Ee,long_term_ref_pics_present_flag:st,num_long_term_ref_pics_sps:He,lt_ref_pic_poc_lsb_sps:Ve,used_by_curr_pic_lt_sps_flag:$,sps_temporal_mvp_enabled_flag:ma,strong_intra_smoothing_enabled_flag:fa,vui_parameters_present_flag:ho,vuiParameters:mo,sps_extension_present_flag:fo,sps_range_extension_flag:mn,sps_multilayer_extension_flag:fn,sps_3d_extension_flag:_n,sps_scc_extension_flag:gn,sps_extension_4bits:xn,spsMultilayerExtension:_o,sps3dExtension:go,sps_extension_data_flag:wn}}function Fs(r){let e=r.read(2),t=!!r.next(),i=r.read(5),o=r.peekBytes(4),n=[];for(let L=0;L<32;L+=1)n[L]=!!r.next();let s=r.peekBytes(6),a=!!r.next(),c=!!r.next(),l=!!r.next(),u=!!r.next(),m,p,d,f,g,b,x,w,v,R;i===4||n[4]||i===5||n[5]||i===6||n[6]||i===7||n[7]||i===8||n[8]||i===9||n[9]||i===10||n[10]||i===11||n[11]?(m=!!r.next(),p=!!r.next(),d=!!r.next(),f=!!r.next(),g=!!r.next(),b=!!r.next(),x=!!r.next(),w=!!r.next(),v=!!r.next(),i===5||n[5]||i===9||n[9]||i===10||n[10]||i===11||n[11]?(R=!!r.next(),r.skip(33)):r.skip(34)):i===2||n[2]?(r.skip(7),w=!!r.next(),r.skip(35)):r.skip(43);let k;return i===1||n[1]||i===2||n[2]||i===3||n[3]||i===4||n[4]||i===5||n[5]||i===9||n[9]||i===11||n[11]?k=!!r.next():r.skip(1),{profile_space:e,tier_flag:t,profile_idc:i,profileCompatibilitySet:o,profile_compatibility_flag:n,constraintSet:s,progressive_source_flag:a,interlaced_source_flag:c,non_packed_constraint_flag:l,frame_only_constraint_flag:u,max_12bit_constraint_flag:m,max_10bit_constraint_flag:p,max_8bit_constraint_flag:d,max_422chroma_constraint_flag:f,max_420chroma_constraint_flag:g,max_monochrome_constraint_flag:b,intra_constraint_flag:x,one_picture_only_constraint_flag:w,lower_bit_rate_constraint_flag:v,max_14bit_constraint_flag:R,inbld_flag:k}}function Gs(r,e,t){let i;e&&(i=Fs(r));let o=r.read(8),n=[],s=[];for(let l=0;l<t;l+=1)n[l]=!!r.next(),s[l]=!!r.next();if(t>0)for(let l=t;l<8;l+=1)r.read(2);let a=[],c=[];for(let l=0;l<t;l+=1)n[l]&&(a[l]=Fs(r)),s[l]&&(c[l]=r.read(8));return{generalProfileTier:i,general_level_idc:o,sub_layer_profile_present_flag:n,sub_layer_level_present_flag:s,subLayerProfileTier:a,sub_layer_level_idc:c}}function Bc(r){let e=[];for(let t=0;t<4;t+=1){e[t]=[];for(let i=0;i<6;i+=t===3?3:1)if(!!!r.next())r.decodeExponentialGolombNumber();else{let n=8,s=Math.min(64,1<<4+(t<<1));t>1&&(n=r.decodeExponentialGolombNumber()+8),e[t][i]=[];for(let a=0;a<s;a+=1){let c=r.decodeExponentialGolombNumber();n=(n+c+256)%256,e[t][i][a]=n}}}return e}function Oc(r,e,t,i){let o=!1;e!==0&&(o=!!r.next());let n=0,s=!1,a=0,c=[],l=[],u=0,m=0,p=[],d=[],f=[],g=[];if(o){e===t&&(n=r.decodeExponentialGolombNumber()),s=!!r.next(),a=r.decodeExponentialGolombNumber();let b=e-(n+1),x=i[b],w=x.num_negative_pics+x.num_positive_pics;for(let _=0;_<=w;_+=1)c[_]=!!r.next(),c[_]?l[_]=!0:l[_]=!!r.next();let v=(1-2*Number(s))*(a+1),R=[],k=[],L=[],P=[],I=0;for(let _=0;_<x.num_negative_pics;_+=1)I-=x.delta_poc_s0_minus1[_]+1,R[_]=I;I=0;for(let _=0;_<x.num_positive_pics;_+=1)I+=x.delta_poc_s1_minus1[_]+1,k[_]=I;let y=0;if(x.num_positive_pics>0)for(let _=x.num_positive_pics-1;_>=0;_-=1)I=k[_]+v,I<0&&l[x.num_negative_pics+_]&&(L[y]=I,d[y]=c[x.num_negative_pics+_],y+=1);v<0&&l[w]&&(L[y]=v,d[y]=c[w],y+=1);for(let _=0;_<x.num_negative_pics;_+=1)I=R[_]+v,I<0&&l[_]&&(L[y]=I,d[y]=c[_],y+=1);u=y;let T=0;for(y=0;y<u;y+=1){let _=L[y];p[y]=-(_-T-1),T=_}if(y=0,x.num_negative_pics>0)for(let _=x.num_negative_pics-1;_>=0;_-=1)I=R[_]+v,I>0&&l[_]&&(P[y]=I,g[y]=c[_],y+=1);v>0&&l[w]&&(P[y]=v,g[y]=c[w],y+=1);for(let _=0;_<x.num_positive_pics;_+=1)I=k[_]+v,I>0&&l[x.num_negative_pics+_]&&(P[y]=I,g[y]=c[x.num_negative_pics+_],y+=1);for(m=y,T=0,y=0;y<m;y+=1){let _=P[y];f[y]=_-T-1,T=_}}else{u=r.decodeExponentialGolombNumber(),m=r.decodeExponentialGolombNumber();for(let b=0;b<u;b+=1)p[b]=r.decodeExponentialGolombNumber(),d[b]=!!r.next();for(let b=0;b<m;b+=1)f[b]=r.decodeExponentialGolombNumber(),g[b]=!!r.next()}return{stRpsIdx:e,num_short_term_ref_pic_sets:t,inter_ref_pic_set_prediction_flag:o,delta_idx_minus1:n,delta_rps_sign:s,abs_delta_rps_minus1:a,used_by_curr_pic_flag:c,use_delta_flag:l,num_negative_pics:u,num_positive_pics:m,delta_poc_s0_minus1:p,used_by_curr_pic_s0_flag:d,delta_poc_s1_minus1:f,used_by_curr_pic_s1_flag:g}}var zc={Unspecified:0,Square:1,_12_11:2,_10_11:3,_16_11:4,_40_33:5,_24_11:6,_20_11:7,_32_11:8,_80_33:9,_18_11:10,_15_11:11,_64_33:12,_160_99:13,_4_3:15,_3_2:16,_2_1:17,Extended:255};function Fc(r,e){let t=!!r.next(),i,o,n;t&&(i=r.read(8),i===zc.Extended&&(o=r.read(16),n=r.read(16)));let s=!!r.next(),a;s&&(a=!!r.next());let c=!!r.next(),l,u,m,p,d,f;c&&(l=r.read(3),u=!!r.next(),m=!!r.next(),m&&(p=r.read(8),d=r.read(8),f=r.read(8)));let g=!!r.next(),b,x;g&&(b=r.decodeExponentialGolombNumber(),x=r.decodeExponentialGolombNumber());let w=!!r.next(),v=!!r.next(),R=!!r.next(),k=!!r.next(),L,P,I,y;k&&(L=r.decodeExponentialGolombNumber(),P=r.decodeExponentialGolombNumber(),I=r.decodeExponentialGolombNumber(),y=r.decodeExponentialGolombNumber());let T=!!r.next(),_,ee,Y,G,be,K;T&&(_=r.read(32),ee=r.read(32),Y=!!r.next(),Y&&(G=r.decodeExponentialGolombNumber()),be=!!r.next(),be&&(K=qs(r,!0,e)));let ht=!!r.next(),S,C,D,M,z,ce,Ie,Ee;return ht&&(S=!!r.next(),C=!!r.next(),D=!!r.next(),M=r.decodeExponentialGolombNumber(),z=r.decodeExponentialGolombNumber(),ce=r.decodeExponentialGolombNumber(),Ie=r.decodeExponentialGolombNumber(),Ee=r.decodeExponentialGolombNumber()),{aspect_ratio_info_present_flag:t,aspect_ratio_idc:i,sar_width:o,sar_height:n,overscan_info_present_flag:s,overscan_appropriate_flag:a,video_signal_type_present_flag:c,video_format:l,video_full_range_flag:u,colour_description_present_flag:m,colour_primaries:p,transfer_characteristics:d,matrix_coeffs:f,chroma_loc_info_present_flag:g,chroma_sample_loc_type_top_field:b,chroma_sample_loc_type_bottom_field:x,neutral_chroma_indication_flag:w,field_seq_flag:v,frame_field_info_present_flag:R,default_display_window_flag:k,def_disp_win_left_offset:L,def_disp_win_right_offset:P,def_disp_win_top_offset:I,def_disp_win_bottom_offset:y,vui_timing_info_present_flag:T,vui_num_units_in_tick:_,vui_time_scale:ee,vui_poc_proportional_to_timing_flag:Y,vui_num_ticks_poc_diff_one_minus1:G,vui_hrd_parameters_present_flag:be,vui_hrd_parameters:K,bitstream_restriction_flag:ht,tiles_fixed_structure_flag:S,motion_vectors_over_pic_boundaries_flag:C,restricted_ref_pic_lists_flag:D,min_spatial_segmentation_idc:M,max_bytes_per_pic_denom:z,max_bits_per_min_cu_denom:ce,log2_max_mv_length_horizontal:Ie,log2_max_mv_length_vertical:Ee}}function qs(r,e,t){let i,o,n,s,a,c,l,u,m,p,d,f,g;e&&(i=!!r.next(),o=!!r.next(),(i||o)&&(n=!!r.next(),n&&(s=r.read(8),a=r.read(5),c=!!r.next(),l=r.read(5)),u=r.read(4),m=r.read(4),n&&(p=r.read(4)),d=r.read(5),f=r.read(5),g=r.read(5)));let b=[],x=[],w=[],v=[],R=[],k=[],L=[];for(let P=0;P<=t;P+=1)b[P]=!!r.next(),b[P]||(x[P]=!!r.next()),x[P]?w[P]=r.decodeExponentialGolombNumber():v[P]=!!r.next(),v[P]||(R[P]=r.decodeExponentialGolombNumber()),i&&(k[P]=Hs(r,P,Ws(R[P]))),o&&(L[P]=Hs(r,P,Ws(R[P])));return{nal_hrd_parameters_present_flag:i,vcl_hrd_parameters_present_flag:o,sub_pic_hrd_params_present_flag:n,tick_divisor_minus2:s,du_cpb_removal_delay_increment_length_minus1:a,sub_pic_cpb_params_in_pic_timing_sei_flag:c,dpb_output_delay_du_length_minus1:l,bit_rate_scale:u,cpb_size_scale:m,cpb_size_du_scale:p,initial_cpb_removal_delay_length_minus1:d,au_cpb_removal_delay_length_minus1:f,dpb_output_delay_length_minus1:g,fixed_pic_rate_general_flag:b,fixed_pic_rate_within_cvs_flag:x,elemental_duration_in_tc_minus1:w,low_delay_hrd_flag:v,cpb_cnt_minus1:R,nalHrdParameters:k,vclHrdParameters:L}}function Hs(r,e,t){let i=[],o=[],n=[],s=[],a=[];for(let c=0;c<t;c+=1)i[c]=r.decodeExponentialGolombNumber(),o[c]=r.decodeExponentialGolombNumber(),e>0&&(a[c]=!!r.next());return{bit_rate_value_minus1:i,cpb_size_value_minus1:o,cpb_size_du_value_minus1:n,bit_rate_du_value_minus1:s,cbr_flag:a}}function Ws(r){return r+1}function Hc(r){let e,t,i,o=0;for(let n of Zi(r)){let s=kc(n),a={...s,data:n,rbsp:n.subarray(2)};switch(s.nal_unit_type){case 32:e=a;break;case 33:t=a;break;case 34:i=a;break;default:continue}if(o+=1,o===3)return{videoParameterSet:e,sequenceParameterSet:t,pictureParameterSet:i}}throw new Error("Invalid data")}function Wc(r){return{inter_view_mv_vert_constraint_flag:!!r.next()}}function Gc(r){let e=[],t=[];e[0]=!!r.next(),t[0]=!!r.next();let i=r.decodeExponentialGolombNumber(),o=!!r.next(),n=!!r.next(),s=!!r.next(),a=!!r.next();e[1]=!!r.next(),t[1]=!!r.next();let c=!!r.next(),l=r.decodeExponentialGolombNumber(),u=!!r.next(),m=!!r.next(),p=!!r.next(),d=!!r.next(),f=!!r.next();return{iv_di_mc_enabled_flag:e,iv_mv_scal_enabled_flag:t,log2_ivmc_sub_pb_size_minus3:i,iv_res_pred_enabled_flag:o,depth_ref_enabled_flag:n,vsp_mc_enabled_flag:s,dbbp_enabled_flag:a,tex_mc_enabled_flag:c,log2_texmc_sub_pb_size_minus3:l,intra_contour_enabled_flag:u,intra_dc_only_wedge_enabled_flag:m,cqt_cu_part_pred_enabled_flag:p,inter_dc_only_enabled_flag:d,skip_intra_enabled_flag:f}}function Qi(r){let{videoParameterSet:e,sequenceParameterSet:t,pictureParameterSet:i}=Hc(r),{profileTierLevel:{generalProfileTier:{profile_space:o,tier_flag:n,profile_idc:s,profileCompatibilitySet:a,constraintSet:c},general_level_idc:l}}=Uc(e.rbsp),{chroma_format_idc:u,pic_width_in_luma_samples:m,pic_height_in_luma_samples:p,conf_win_left_offset:d=0,conf_win_right_offset:f=0,conf_win_top_offset:g=0,conf_win_bottom_offset:b=0}=Mc(t.rbsp),x=Lc(u),w=Nc(u),v=m-x*(d+f),R=p-w*(g+b);return{videoParameterSet:e,sequenceParameterSet:t,pictureParameterSet:i,generalProfileSpace:o,generalProfileIndex:s,generalProfileCompatibilitySet:a,generalTierFlag:n,generalLevelIndex:l,generalConstraintSet:c,encodedWidth:m,encodedHeight:p,cropLeft:d,cropRight:f,cropTop:g,cropBottom:b,croppedWidth:v,croppedHeight:R}}var qc="scrcpy",Ji=class{adb;options;socketName;constructor(e,t){this.adb=e,this.options=t,this.socketName=this.getSocketName()}initialize(){}getSocketName(){let e="localabstract:"+qc;return this.options.scid!==void 0&&(e+="_"+this.options.scid.padStart(8,"0")),e}dispose(){}},en=class extends Ji{#e=!1;#t(){return this.adb.createSocket(this.socketName)}async#r(e){for(let t=0;!this.#e&&t<100;t+=1)try{let i=await this.#t();if(e){let o=new Z(i.readable);return await o.readExactly(1),{readable:o.release(),writable:i.writable}}return i}catch{await Dr(100)}throw new Error("Can't connect to server after 100 retries")}async getStreams(){let{sendDummyByte:e}=this.options,t={};if(this.options.video){let i=await this.#r(e);t.video=i.readable,e=!1}if(this.options.audio){let i=await this.#r(e);t.audio=i.readable,e=!1}if(this.options.control){let i=await this.#r(e);t.control=i,e=!1}return t}dispose(){this.#e=!0}},tn=class extends Ji{#e;#t;async initialize(){await this.adb.reverse.remove(this.socketName).catch(i=>{if(i instanceof kt)throw i});let e,t=new W(i=>{e=i});this.#e=t.getReader(),this.#t=await this.adb.reverse.add(this.socketName,async i=>{await e.enqueue(i)})}async#r(){return(await this.#e.read()).value}async getStreams(){let e={};if(this.options.video){let t=await this.#r();e.video=t.readable}if(this.options.audio){let t=await this.#r();e.audio=t.readable}if(this.options.control){let t=await this.#r();e.control=t}return e}dispose(){this.adb.reverse.remove(this.#t).catch(Qr)}};var rn=class{#e;#t;get metadata(){return this.#t}#r;get stream(){return this.#r}#i=new lt;get sizeChanged(){return this.#i.event}#n=0;get width(){return this.#n}#o=0;get height(){return this.#o}constructor(e,t,i){this.#e=e,this.#t=t,this.#r=i.pipeThrough(this.#e.createMediaStreamTransformer()).pipeThrough(new Yr(o=>{if(o.type==="configuration")switch(t.codec){case ue.H264:this.#c(o.data);break;case ue.H265:this.#a(o.data);break;case ue.AV1:break}else t.codec===ue.AV1&&this.#s(o.data)}))}#c(e){let{croppedWidth:t,croppedHeight:i}=lr(e);this.#n=t,this.#o=i,this.#i.fire({width:t,height:i})}#a(e){let{croppedWidth:t,croppedHeight:i}=Qi(e);this.#n=t,this.#o=i,this.#i.fire({width:t,height:i})}#s(e){let i=new bt(e).searchSequenceHeaderObu();if(!i)return;let{max_frame_width_minus_1:o,max_frame_height_minus_1:n}=i,s=o+1,a=n+1;this.#n=s,this.#o=a,this.#i.fire({width:s,height:a})}};function Vc(r){return new W(async e=>{for(let t of r)await e.enqueue(t)})}function jc(...r){return new W(async e=>{for(let t of r){let i=t.getReader();for(;;){let{done:o,value:n}=await i.read();if(o)break;await e.enqueue(n)}}})}var jt=class extends Error{output;constructor(e){super("scrcpy server exited prematurely"),this.output=e}},Xt=class r{static async pushServer(e,t,i=jn){let o=await e.sync();try{await o.write({filename:i,file:t})}finally{await o.dispose()}}static async start(e,t,i){let o,n;try{try{o=i.createConnection(e),await o.initialize()}catch(p){if(p instanceof kt)i.value.tunnelForward=!0,o=i.createConnection(e),await o.initialize();else throw o=void 0,p}let s=[`CLASSPATH=${t}`,"app_process","/","com.genymobile.scrcpy.Server",i.version,...i.serialize()];i.spawner?n=await i.spawner.spawn(s):n=await e.subprocess.noneProtocol.spawn(s);let a=n.output.pipeThrough(new ft).pipeThrough(new Kr(`
`)),c=[],l=new at,u=a.pipeTo(new B({write(p){c.push(p)}}),{signal:l.signal,preventCancel:!0}).catch(p=>{if(!l.signal.aborted)throw p}),m=await Promise.race([n.exited.then(()=>{throw new jt(c)}),o.getStreams()]);return l.abort(),await u,new r({options:i,process:n,output:jc(Vc(c),a),videoStream:m.video,audioStream:m.audio,controlStream:m.control})}catch(s){throw await n?.kill(),s}finally{o?.dispose()}}static getEncoders(e,t,i){return i.setListEncoders(),i.getEncoders(e,t)}static getDisplays(e,t,i){return i.setListDisplays(),i.getDisplays(e,t)}#e;#t;#r;get output(){return this.#r}get exited(){return this.#t.exited}#i;get videoStream(){return this.#i}#n;get audioStream(){return this.#n}#o;get controller(){return this.#o}get clipboard(){return this.#e.clipboard}constructor({options:e,process:t,output:i,videoStream:o,audioStream:n,controlStream:s}){this.#e=e,this.#t=t,this.#r=i,this.#i=o?this.#a(o):void 0,this.#n=n?this.#s(n):void 0,s&&(this.#o=new Ri(s.writable.getWriter(),e),this.#c(s.readable).catch(()=>{}))}async#c(e){let t=new Z(e);try{for(;;){let i;try{i=(await t.readExactly(1))[0]}catch(o){if(o instanceof et){this.#e.deviceMessageParsers.close();break}throw o}await this.#e.deviceMessageParsers.parse(i,t)}}catch(i){this.#e.deviceMessageParsers.error(i),await Or(t)}}async#a(e){let{metadata:t,stream:i}=await this.#e.parseVideoStreamMetadata(e);return new rn(this.#e,t,i)}async#s(e){if(!this.#e.parseAudioStreamMetadata)throw new Error("parsing audio stream is not supported in this version");let t=await this.#e.parseAudioStreamMetadata(e);switch(t.type){case"disabled":case"errored":return t;case"success":return{...t,stream:t.stream.pipeThrough(this.#e.createMediaStreamTransformer())};default:throw new Error(`Unexpected audio metadata type ${t.type}`)}}async close(){await this.#t.kill()}};async function Vs(r,e,t){try{throw await(await Xt.start(r,e,t)).close(),new Error("Unexpected server output")}catch(i){if(i instanceof jt){if(i.output[0]?.startsWith("[server] ERROR:"))throw i;let o=[];for(let n of i.output){let s=t.parseDisplay(n);s&&o.push(s)}return o}throw i}}async function io(r,e,t){try{throw await(await Xt.start(r,e,t)).close(),new Error("Unexpected server output")}catch(i){if(i instanceof jt){if(i.output[0]?.startsWith("[server] ERROR:"))throw i;let o=[];for(let n of i.output){let s=t.parseEncoder(n);s&&o.push(s)}return o}throw i}}function no(r,e){let t={scid:Mt(e.scid,void 0),video:e.video,audio:e.audio,control:e.control,sendDummyByte:e.sendDummyByte};return e.tunnelForward?new en(r,t):new tn(r,t)}var nn=class extends Pr{version;spawner;constructor(e,t){super(e),this.version=t?.version??"3.3.3",this.spawner=t?.spawner}getEncoders(e,t){return io(e,t,this)}getDisplays(e,t){return Vs(e,t,this)}createConnection(e){return no(e,this.value)}};var oo=class extends nn{constructor(e,t){super(e,t)}};function so(r){return r.toString(16).toUpperCase()}function on(r){return r.toString(16).toUpperCase().padStart(2,"0")}function dr(r){return r.toString(10).padStart(2,"0")}var sn=class{#e;#t;#r;#i;#n=!1;constructor(e,t,i){this.#e=e,this.#t=t,this.#r=i}#o(e){let i=new bt(e).searchSequenceHeaderObu();if(!i)return;let{seq_profile:o,seq_level_idx:[n=0],max_frame_width_minus_1:s,max_frame_height_minus_1:a,color_config:{BitDepth:c,mono_chrome:l,subsampling_x:u,subsampling_y:m,chroma_sample_position:p,color_description_present_flag:d}}=i,f,g,b,x;d?{color_primaries:f,transfer_characteristics:g,matrix_coefficients:b,color_range:x}=i.color_config:(f=bt.ColorPrimaries.Bt709,g=bt.TransferCharacteristics.Bt709,b=bt.MatrixCoefficients.Bt709,x=!1);let w=s+1,v=a+1;this.#t(w,v);let R=["av01",o.toString(16),dr(n)+(i.seq_tier[0]?"H":"M"),dr(c),l?"1":"0",(u?"1":"0")+(m?"1":"0")+p.toString(),dr(f),dr(g),dr(b),x?"1":"0"].join(".");this.#i={codec:R,hardwareAcceleration:this.#r?.hardwareAcceleration??"no-preference",optimizeForLatency:!0},this.#n=!1}decode(e){if(e.type!=="configuration"){if(this.#o(e.data),!this.#i)throw new Error("Decoder not configured");e.keyframe&&(this.#e.decodeQueueSize?(this.#e.reset(),this.#e.configure(this.#i),this.#n=!0):this.#n||(this.#e.configure(this.#i),this.#n=!0)),this.#e.decode(new EncodedVideoChunk({type:e.keyframe?"key":"delta",timestamp:0,data:e.data}))}}};var ur=class{#e;#t;#r=!1;constructor(e){this.#e=e}#i(e,t){this.#e.configure(e),this.#r=!0;let{raw:i}=e,o=new Uint8Array(i.length+t.data.length);o.set(i,0),o.set(t.data,i.length),this.#e.decode(new EncodedVideoChunk({type:"key",timestamp:0,data:o}))}decode(e){if(e.type==="configuration"){this.#t={...this.configure(e.data),raw:e.data},this.#r=!1;return}if(!this.#t)throw new Error("Decoder not configured");if(e.keyframe){if(this.#e.decodeQueueSize){this.#e.reset(),this.#i(this.#t,e);return}if(!this.#r){this.#i(this.#t,e);return}}if(!this.#r){if(e.keyframe===void 0){this.#i(this.#t,e);return}throw new Error("Expect a keyframe but got a delta frame")}this.#e.decode(new EncodedVideoChunk({type:e.keyframe===!1?"delta":"key",timestamp:0,data:e.data}))}};var an=class extends ur{#e;#t;constructor(e,t,i){super(e),this.#e=t,this.#t=i}configure(e){let{profileIndex:t,constraintSet:i,levelIndex:o,croppedWidth:n,croppedHeight:s}=lr(e);return this.#e(n,s),{codec:"avc1."+on(t)+on(i)+on(o),hardwareAcceleration:this.#t?.hardwareAcceleration??"no-preference",optimizeForLatency:!0}}};var cn=class extends ur{#e;#t;constructor(e,t,i){super(e),this.#e=t,this.#t=i}configure(e){let{generalProfileSpace:t,generalProfileIndex:i,generalProfileCompatibilitySet:o,generalTierFlag:n,generalLevelIndex:s,generalConstraintSet:a,croppedWidth:c,croppedHeight:l}=Qi(e);return this.#e(c,l),{codec:["hev1",["","A","B","C"][t]+i.toString(),so(vt(o,0)),(n?"H":"L")+s.toString(),...Array.from(a,so)].join("."),codedWidth:c,codedHeight:l,hardwareAcceleration:this.#t?.hardwareAcceleration??"no-preference",optimizeForLatency:!0}}};var ln=class{#e;#t=new ReadableStream({start:e=>{this.#e=e},pull:e=>{e.enqueue(this.#i())}},{highWaterMark:0});#r=this.#t.getReader();#i;#n=0;#o;constructor(e,t){this.#i=e,this.#o=t}async borrow(){return(await this.#r.read()).value}return(e){this.#n<this.#o&&(this.#e.enqueue(e),this.#n+=1)}};var dn=class{#e;#t;constructor(){typeof OffscreenCanvas<"u"?this.#e=new OffscreenCanvas(1,1):(this.#e=document.createElement("canvas"),this.#e.width=1,this.#e.height=1),this.#t=this.#e.getContext("bitmaprenderer",{alpha:!1})}async capture(e){this.#e.width=e.displayWidth,this.#e.height=e.displayHeight;let t=await createImageBitmap(e);return this.#t.transferFromImageBitmap(t),this.#e instanceof OffscreenCanvas?await this.#e.convertToBlob({type:"image/png"}):new Promise((i,o)=>{this.#e.toBlob(n=>{n?i(n):o(new Error("Failed to convert canvas to blob"))},"image/png")})}};var js=new ln(()=>new dn,4),ao=class{static get isSupported(){return typeof globalThis.VideoDecoder<"u"}static capabilities={h264:{},h265:{},av1:{}};#e;get codec(){return this.#e}#t;get renderer(){return this.#t}#r;#i;#n;get writable(){return this.#n}#o;#c;#a=0;#s=0;get framesRendered(){return this.#s}#l=0;get framesSkipped(){return this.#l}#d=new lt;get sizeChanged(){return this.#d.event}#m=0;get width(){return this.#m}#h=0;get height(){return this.#h}#p;#g=!1;#u;#f;#x=0;constructor({codec:e,renderer:t,...i}){switch(this.#e=e,this.#t=t,this.#r=i,this.#p=new VideoDecoder({output:o=>{if(this.#f?.close(),this.#f=o.clone(),this.#g){this.#u&&(this.#u.close(),this.#l+=1),this.#u=o;return}this.#y(o)},error:o=>{this.#w(o)}}),this.#e){case ue.H264:this.#i=new an(this.#p,this.#_,this.#r);break;case ue.H265:this.#i=new cn(this.#p,this.#_,this.#r);break;case ue.AV1:this.#i=new sn(this.#p,this.#_,this.#r);break;default:throw new Error(`Unsupported codec: ${this.#e}`)}this.#n=new B({start:o=>{this.#o?o.error(this.#o):this.#c=o},write:o=>{this.#i.decode(o)}}),this.#b()}#w(e){if(this.#c)try{this.#c.error(e)}catch{}else this.#o=e}async#y(e){try{if(this.#g=!0,this.#_(e.displayWidth,e.displayHeight),await this.#t.draw(e),this.#a+=1,e.close(),this.#u){let t=this.#u;this.#u=void 0,await this.#y(t)}this.#g=!1}catch(t){this.#w(t)}}#_=(e,t)=>{this.#t.setSize(e,t),this.#m=e,this.#h=t,this.#d.fire({width:e,height:t})};#b=()=>{this.#a>0&&(this.#s+=1,this.#l+=this.#a-1,this.#a=0),this.#x=requestAnimationFrame(this.#b)};async snapshot(){let e=this.#f;if(!e)return;let t=await js.borrow(),i=await t.capture(e);return js.return(t),i}dispose(){cancelAnimationFrame(this.#x),this.#p.state!=="closed"&&this.#p.close(),this.#u?.close(),this.#f?.close()}};var pr=xo(Ks(),1),pa=xo(ca(),1);var Ir,la=!1,co=[],pn=0,lo=new Map;function Xc(r,e){return lo.set(r,e),{dispose(){lo.delete(r)}}}var hn=class extends $t{streamId;#e=new _t;get onPictureReady(){return this.#e.event}constructor(e){super(),this.streamId=e,this.addDisposable(Xc(e,this.#t))}#t=e=>{this.#e.fire(e)};feed(e){Ir.postMessage({type:"decode",data:e,offset:0,length:e.byteLength,renderStateId:this.streamId},[e])}dispose(){super.dispose(),Ir.postMessage({type:"release",renderStateId:this.streamId})}};function da(){if(Ir||(Ir=new Worker(new URL("./worker.js",import.meta.url),{type:"module"}),Ir.addEventListener("message",({data:e})=>{switch(e.type){case"decoderReady":la=!0;for(let t of co)t.resolve(new hn(pn)),pn+=1;co.length=0;break;case"pictureReady":lo.get(e.renderStateId)?.(e);break}})),!la){let e=new U;return co.push(e),e.promise}let r=new hn(pn);return pn+=1,Promise.resolve(r)}var Yc=()=>{};function hr(){if(typeof document<"u")return document.createElement("canvas");if(typeof OffscreenCanvas<"u")return new OffscreenCanvas(1,1);throw new Error("no canvas input found nor any canvas can be created")}var ua=class{static capabilities={h264:{maxProfile:Os.Baseline,maxLevel:zs.Level4}};#e;get renderer(){return this.#e}#t=new lt;get sizeChanged(){return this.#t.event}#r=0;get width(){return this.#r}#i=0;get height(){return this.#i}#n=0;get framesRendered(){return this.#n}#o=0;get framesSkipped(){return this.#o}#c;get writable(){return this.#c}#a;#s;constructor({canvas:e}={}){e?this.#e=e:this.#e=hr(),this.#c=new B({write:async t=>{switch(t.type){case"configuration":await this.#l(t.data);break;case"data":{if(!this.#s)throw new Error("Decoder not configured");(await this.#s.promise).feed(t.data.slice().buffer);break}}}})}async#l(e){if(this.dispose(),this.#s=new U,!this.#a){let f=hr(),g={failIfMajorPerformanceCaveat:!0},b=f.getContext("webgl2",g)||f.getContext("webgl",g);this.#a=pa.default.attach(this.#e,{webGL:!!b})}let{encodedWidth:t,encodedHeight:i,croppedWidth:o,croppedHeight:n,cropLeft:s,cropTop:a}=lr(e);this.#r=o,this.#i=n,this.#t.fire({width:o,height:n});let c=t/2,l=i/2,u=pr.default.format({width:t,height:i,chromaWidth:c,chromaHeight:l,cropLeft:s,cropTop:a,cropWidth:o,cropHeight:n,displayWidth:o,displayHeight:n}),m=await da();this.#s.resolve(m);let p=t*i,d=p+c*l;m.onPictureReady(({data:f})=>{this.#n+=1;let g=new Uint8Array(f),b=pr.default.frame(u,pr.default.lumaPlane(u,g,t,0),pr.default.chromaPlane(u,g,c,p),pr.default.chromaPlane(u,g,c,d));this.#a.drawFrame(b)}),m.feed(e.slice().buffer)}dispose(){this.#s?.promise.then(e=>e.dispose()).catch(Yc),this.#s=void 0}};var mr=class{#e;get canvas(){return this.#e}constructor(e){e?this.#e=e:this.#e=hr()}setSize(e,t){(this.#e.width!==e||this.#e.height!==t)&&(this.#e.width=e,this.#e.height=t)}};var uo=class extends mr{#e;constructor(e){super(e),this.#e=this.canvas.getContext("bitmaprenderer",{alpha:!1})}async draw(e){let t=await createImageBitmap(e);this.#e.transferFromImageBitmap(t)}};var Kc=Promise.resolve();function ha(r,e){let t={powerPreference:"low-power",alpha:!1,failIfMajorPerformanceCaveat:!0,preserveDrawingBuffer:!!e};return r.getContext("webgl2",t)||r.getContext("webgl",t)}var po=class r extends mr{static vertexShaderSource=`
        attribute vec2 xy;

        varying highp vec2 uv;

        void main(void) {
            gl_Position = vec4(xy, 0.0, 1.0);
            // Map vertex coordinates (-1 to +1) to UV coordinates (0 to 1).
            // UV coordinates are Y-flipped relative to vertex coordinates.
            uv = vec2((1.0 + xy.x) / 2.0, (1.0 - xy.y) / 2.0);
        }
`;static fragmentShaderSource=`
        varying highp vec2 uv;

        uniform sampler2D texture;

        void main(void) {
            gl_FragColor = texture2D(texture, uv);
        }
`;static get isSupported(){let e=hr();return!!ha(e)}#e;constructor(e,t){super(e);let i=ha(this.canvas,t);if(!i)throw new Error("WebGL not supported");this.#e=i;let o=i.createShader(i.VERTEX_SHADER);if(i.shaderSource(o,r.vertexShaderSource),i.compileShader(o),!i.getShaderParameter(o,i.COMPILE_STATUS))throw new Error(i.getShaderInfoLog(o));let n=i.createShader(i.FRAGMENT_SHADER);if(i.shaderSource(n,r.fragmentShaderSource),i.compileShader(n),!i.getShaderParameter(n,i.COMPILE_STATUS))throw new Error(i.getShaderInfoLog(n));let s=i.createProgram();if(i.attachShader(s,o),i.attachShader(s,n),i.linkProgram(s),!i.getProgramParameter(s,i.LINK_STATUS))throw new Error(i.getProgramInfoLog(s));i.useProgram(s);let a=i.createBuffer();i.bindBuffer(i.ARRAY_BUFFER,a),i.bufferData(i.ARRAY_BUFFER,new Float32Array([-1,-1,-1,1,1,1,1,-1]),i.STATIC_DRAW);let c=i.getAttribLocation(s,"xy");i.vertexAttribPointer(c,2,i.FLOAT,!1,0,0),i.enableVertexAttribArray(c);let l=i.createTexture();i.bindTexture(i.TEXTURE_2D,l),i.texParameteri(i.TEXTURE_2D,i.TEXTURE_MAG_FILTER,i.NEAREST),i.texParameteri(i.TEXTURE_2D,i.TEXTURE_MIN_FILTER,i.NEAREST),i.texParameteri(i.TEXTURE_2D,i.TEXTURE_WRAP_S,i.CLAMP_TO_EDGE),i.texParameteri(i.TEXTURE_2D,i.TEXTURE_WRAP_T,i.CLAMP_TO_EDGE)}draw(e){let t=this.#e;return t.texImage2D(t.TEXTURE_2D,0,t.RGBA,t.RGBA,t.UNSIGNED_BYTE,e),t.viewport(0,0,t.drawingBufferWidth,t.drawingBufferHeight),t.drawArrays(t.TRIANGLE_FAN,0,4),Kc}};export{kn as Adb,Fn as AdbDaemonTransport,Ct as AdbDaemonWebUsbDevice,Gn as AdbDaemonWebUsbDeviceManager,Xt as AdbScrcpyClient,oo as AdbScrcpyOptionsLatest,Ci as AdbWebCredentialStore,qn as AndroidKeyEventAction,hc as AndroidMotionEventAction,mc as AndroidMotionEventButton,fc as AndroidScreenPowerMode,uo as BitmapVideoFrameRenderer,jn as DefaultServerPath,oe as ScrcpyPointerId,ao as WebCodecsVideoDecoder,po as WebGLVideoFrameRenderer};
/*! Bundled license information:

yuv-canvas/src/depower.js:
  (**
   * Convert a ratio into a bit-shift count; for instance a ratio of 2
   * becomes a bit-shift of 1, while a ratio of 1 is a bit-shift of 0.
   *
   * @author Brooke Vibber <bvibber@pobox.com>
   * @copyright 2016-2024
   * @license MIT-style
   *
   * @param {number} ratio - the integer ratio to convert.
   * @returns {number} - number of bits to shift to multiply/divide by the ratio.
   * @throws exception if given a non-power-of-two
   *)

yuv-canvas/src/YCbCr.js:
  (**
   * Basic YCbCr->RGB conversion
   *
   * @author Brooke Vibber <bvibber@pobox.com>
   * @copyright 2014-2024
   * @license MIT-style
   *
   * @param {YUVFrame} buffer - input frame buffer
   * @param {Uint8ClampedArray} output - array to draw RGBA into
   * Assumes that the output array already has alpha channel set to opaque.
   *)
*/
TANGO_EOF

cat << 'SECOND_SCREEN_SH_EOF' > "$INSTALL_DIR/second-screen.sh"
#!/bin/bash
# WebScrcpy — Second Screen over USB
#
#   ./second-screen.sh
#
# Connects a phone or tablet as a second screen for this Mac over a USB cable.
# Uses `adb reverse` so the device reaches the bridge at 127.0.0.1 — no Wi-Fi,
# no IP address, and nothing to type.
set -u
cd "$(dirname "$0")"

BRIDGE_PORT="${WIFI_BRIDGE_PORT:-8765}"
DEVICE_URL="http://127.0.0.1:${BRIDGE_PORT}/second-screen.html"

say() { printf '%s\n' "$*"; }
die() { printf '\n❌ %s\n' "$*" >&2; exit 1; }

say "=================================================="
say "   WebScrcpy — Second Screen (USB)"
say "=================================================="
say ""

# ---------------------------------------------------------------- adb
ADB_BIN=""
for p in "$(command -v adb 2>/dev/null)" \
         "/opt/homebrew/bin/adb" \
         "/usr/local/bin/adb" \
         "$HOME/homebrew/bin/adb" \
         "$HOME/Library/Android/sdk/platform-tools/adb"; do
    if [ -n "$p" ] && [ -x "$p" ]; then ADB_BIN="$p"; break; fi
done
[ -n "$ADB_BIN" ] || die "adb not found. Install it with: brew install android-platform-tools"
say "✅ adb: $ADB_BIN"

# ---------------------------------------------------------------- device
say ""
say "🔌 Plug your phone or tablet in with a USB cable"
say "   Disconnect USB Mirror in WebScrcpy first so adb can use the cable."
say "   Unlock it and tap 'Allow' when it asks about USB debugging."
say ""

SERIAL=""
for i in $(seq 1 30); do
    SERIAL=$("$ADB_BIN" devices 2>/dev/null | awk '$2=="device" && $1 !~ /:/ {print $1; exit}')
    [ -n "$SERIAL" ] && break
    printf '   waiting for device… (%s/30)\r' "$i"
    sleep 1
done
say ""
[ -n "$SERIAL" ] || die "No USB device detected. Disconnect WebScrcpy USB Mirror and other scrcpy sessions, check the data cable, and allow USB debugging."
say "✅ Device: $SERIAL"

MODEL=$("$ADB_BIN" -s "$SERIAL" shell getprop ro.product.model 2>/dev/null | tr -d '\r')
say "   Model: ${MODEL:-unknown}"

# ---------------------------------------------------------------- bridge
if ! curl -fsS --max-time 3 "http://127.0.0.1:${BRIDGE_PORT}/devices" >/dev/null 2>&1; then
    say ""
    say "⚠️  The Wi-Fi helper is not running on port ${BRIDGE_PORT}."
    say "   Starting it for this session…"
    if command -v node >/dev/null 2>&1; then
        (node wifi-bridge.mjs >/tmp/webscrcpy-bridge.log 2>&1 &)
        for i in $(seq 1 20); do
            curl -fsS --max-time 2 "http://127.0.0.1:${BRIDGE_PORT}/devices" >/dev/null 2>&1 && break
            sleep 0.5
        done
    fi
    if ! curl -fsS --max-time 3 "http://127.0.0.1:${BRIDGE_PORT}/devices" >/dev/null 2>&1; then
        die "Could not start the helper. Run: node wifi-bridge.mjs"
    fi
fi
say "✅ Helper running on port ${BRIDGE_PORT}"

# ---------------------------------------------------------------- reverse
# The device's 127.0.0.1:8765 is forwarded to this Mac's bridge. This is what
# removes the need for Wi-Fi or an IP address.
say ""
say "🔗 Wiring the device to this Mac…"
if ! "$ADB_BIN" -s "$SERIAL" reverse "tcp:${BRIDGE_PORT}" "tcp:${BRIDGE_PORT}" >/dev/null 2>&1; then
    die "adb reverse failed. Some devices disable it; try another cable or port."
fi
say "✅ 127.0.0.1:${BRIDGE_PORT} on the device → this Mac"

# ---------------------------------------------------------------- open it
say ""
say "🚀 Opening the second screen on the device…"
"$ADB_BIN" -s "$SERIAL" shell am start \
    -a android.intent.action.VIEW \
    -d "$DEVICE_URL" >/dev/null 2>&1 || true

# Some devices open the browser in the background; bring it forward.
"$ADB_BIN" -s "$SERIAL" shell input keyevent KEYCODE_WAKEUP >/dev/null 2>&1 || true
"$ADB_BIN" -s "$SERIAL" shell wm dismiss-keyguard >/dev/null 2>&1 || true
"$ADB_BIN" -s "$SERIAL" shell am start \
    -a android.intent.action.VIEW \
    -d "$DEVICE_URL" >/dev/null 2>&1 || true

say ""
say "=================================================="
say "🎉 Second screen is ready"
say ""
say "   Open: $DEVICE_URL"
say "   If the browser did not open, type that address"
say "   in the device's browser manually."
say ""
say "   Tap 'Start' on the device. Your Mac's screen"
say "   appears, and taps control the Mac."
say "=================================================="
say ""

# Report the macOS permissions this needs, so a denied one is obvious now
# rather than looking like "the screen is just black".
PERMS=$(curl -fsS --max-time 20 "http://127.0.0.1:${BRIDGE_PORT}/screen/permissions" 2>/dev/null || true)
if [ -n "$PERMS" ]; then
    case "$PERMS" in
        *'"screenRecording":true'*) say "✅ Screen Recording is allowed" ;;
        *)
            say "⚠️  Screen Recording is NOT allowed yet:"
            say "   System Settings → Privacy & Security → Screen Recording"
            say "   Enable it for Terminal (or your terminal app), then rerun."
            ;;
    esac
    case "$PERMS" in
        *'"accessibility":true'*) say "✅ Accessibility is allowed" ;;
        *)
            say "⚠️  Accessibility is NOT allowed yet:"
            say "   System Settings → Privacy & Security → Accessibility"
            say "   Enable it for Terminal (or your terminal app)."
            say "   Without it the screen shows, but taps do nothing."
            ;;
    esac
fi

say ""
say "Press Ctrl+C here to stop."
say ""

# Keep the reverse tunnel alive while this script runs.
trap 'say ""; say "Stopping…"; "$ADB_BIN" -s "$SERIAL" reverse --remove-all >/dev/null 2>&1; exit 0' INT TERM
while true; do
    sleep 5
    if ! "$ADB_BIN" devices 2>/dev/null | grep -q "^${SERIAL}.*device"; then
        say "⚠️  Device disconnected."
        exit 1
    fi
done
SECOND_SCREEN_SH_EOF

cat << 'SECOND_SCREEN_PAGE_EOF' > "$INSTALL_DIR/second-screen.html"
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no,viewport-fit=cover">
<meta name="theme-color" content="#09090b">
<title>WebScrcpy — Second Screen</title>
<style>
  * { margin: 0; padding: 0; box-sizing: border-box; -webkit-tap-highlight-color: transparent; }
  html, body {
    width: 100%; height: 100%; overflow: hidden; background: #000; color: #fafafa;
    font-family: -apple-system, BlinkMacSystemFont, "Helvetica Neue", Arial, sans-serif;
    overscroll-behavior: none; touch-action: none;
  }
  #stage { position: fixed; inset: 0; display: flex; align-items: center; justify-content: center; }
  #screen {
    display: block; width: 100%; height: 100%; object-fit: contain;
    background: #000; cursor: none;
  }
  #screen.hidden { display: none; }

  /* ---------------------------------------------------------------- overlay */
  #overlay {
    position: fixed; inset: 0; display: flex; flex-direction: column;
    align-items: center; justify-content: center; gap: 18px; padding: 32px;
    background: radial-gradient(circle at 50% 40%, #18181b 0%, #09090b 70%);
    text-align: center; z-index: 20;
  }
  #overlay.gone { display: none; }
  .logo { font-size: 13px; letter-spacing: .3em; text-transform: uppercase; color: #34d399; font-weight: 600; }
  h1 { font-size: 26px; font-weight: 700; line-height: 1.25; }
  h1 span { color: #34d399; }
  .hint { font-size: 14px; color: #a1a1aa; line-height: 1.6; max-width: 30em; }
  .field {
    display: flex; gap: 8px; width: 100%; max-width: 420px; margin-top: 6px;
  }
  input {
    flex: 1; min-width: 0; padding: 13px 15px; border-radius: 11px;
    background: #18181b; border: 1px solid #3f3f46; color: #fafafa;
    font-size: 15px; font-family: inherit; outline: none;
  }
  input:focus { border-color: #34d399; }
  button {
    padding: 13px 22px; border-radius: 11px; border: 0; font-size: 15px;
    font-weight: 600; font-family: inherit; background: #34d399; color: #052e1c;
    cursor: pointer; transition: filter .15s ease;
  }
  button:active { filter: brightness(.9); }
  button:disabled { opacity: .5; }
  button.ghost { background: #27272a; color: #e4e4e7; }
  #status { font-size: 13px; color: #71717a; min-height: 1.4em; }
  #status.err { color: #f87171; }
  #status.ok { color: #34d399; }
  #perms { font-size: 13px; line-height: 1.9; color: #a1a1aa; display: none; }
  #perms.show { display: block; }
  #perms .row { display: flex; align-items: center; gap: 8px; justify-content: center; }
  #perms .dot { width: 7px; height: 7px; border-radius: 50%; flex: none; }
  #perms .dot.ok { background: #34d399; }
  #perms .dot.bad { background: #f59e0b; }

  /* ---------------------------------------------------------------- toolbar */
  #toolbar {
    position: fixed; top: 0; left: 0; right: 0; z-index: 15;
    display: flex; align-items: center; gap: 8px; padding: 8px 12px;
    background: linear-gradient(#000c, #0000); transition: opacity .25s ease;
    padding-top: max(8px, env(safe-area-inset-top));
  }
  #toolbar.idle { opacity: 0; pointer-events: none; }
  #toolbar button {
    padding: 8px 14px; font-size: 13px; border-radius: 9px;
    background: #18181bcc; color: #e4e4e7; border: 1px solid #3f3f46;
    backdrop-filter: blur(10px);
  }
  #toolbar .spacer { flex: 1; }
  #stats { font-size: 11px; color: #a1a1aa; font-variant-numeric: tabular-nums; }
</style>
</head>
<body>

<div id="stage">
  <video id="screen" class="hidden" playsinline muted autoplay></video>
</div>

<div id="toolbar" class="idle">
  <button id="btnFull" type="button">⛶ Fullscreen</button>
  <span class="spacer"></span>
  <span id="stats"></span>
  <button id="btnStop" type="button">Stop</button>
</div>

<div id="overlay">
  <div class="logo">WebScrcpy</div>
  <h1>Use this device as a<br><span>second screen</span></h1>
  <p class="hint" id="hint">
    Connect this tablet to your Mac with a USB cable, then open this page on it.
  </p>
  <div class="field">
    <input id="url" type="url" spellcheck="false" autocapitalize="off"
           placeholder="http://127.0.0.1:8765">
    <button id="btnStart" type="button">Start</button>
  </div>
  <div id="status"></div>
  <div id="perms"></div>
</div>

<script>
(() => {
  'use strict';

  const $ = (id) => document.getElementById(id);
  const video = $('screen');
  const overlay = $('overlay');
  const toolbar = $('toolbar');
  const statusEl = $('status');
  const statsEl = $('stats');
  const urlInput = $('url');

  let inputSocket = null;
  let started = false;
  let idleTimer = null;
  let lastTouchAt = 0;

  // With adb reverse, 127.0.0.1:8765 on the tablet is the Mac's bridge.
  const defaultBase = `${location.protocol}//${location.hostname || '127.0.0.1'}${location.port ? ':' + location.port : ':8765'}`;
  urlInput.value = localStorage.getItem('webscrcpy.screenBase') || defaultBase;

  const setStatus = (text, kind = '') => {
    statusEl.textContent = text;
    statusEl.className = kind;
  };

  // ------------------------------------------------------------ MediaSource
  // The bridge sends fragmented MP4, which MSE plays as it arrives. This is
  // what keeps latency low compared with a plain <video src> download.
  function supportsMse() {
    return typeof MediaSource !== 'undefined'
      && MediaSource.isTypeSupported('video/mp4; codecs="avc1.640028"');
  }

  // Network chunks split MP4 boxes at arbitrary offsets. appendBuffer rejects a
  // partial box ("Failed to execute 'appendBuffer'"), which made roughly half
  // of the streams start black. This accumulates bytes and emits whole
  // fragments, each starting at a moof box.
  function createBoxSplitter() {
    let buffer = new Uint8Array(0);

    const readUint32 = (bytes, offset) =>
      ((bytes[offset] << 24) >>> 0) + (bytes[offset + 1] << 16)
      + (bytes[offset + 2] << 8) + bytes[offset + 3];

    return function push(chunk) {
      const merged = new Uint8Array(buffer.length + chunk.length);
      merged.set(buffer, 0);
      merged.set(chunk, buffer.length);
      buffer = merged;

      // Locate complete box boundaries first.
      const boxes = [];
      let offset = 0;
      for (;;) {
        if (buffer.length - offset < 8) break;
        let size = readUint32(buffer, offset);
        let headerSize = 8;
        if (size === 1) {
          if (buffer.length - offset < 16) break;
          size = Number(readUint32(buffer, offset + 8)) * 4294967296
            + readUint32(buffer, offset + 12);
          headerSize = 16;
        } else if (size === 0) {
          break; // runs to end of stream; unknown boundary
        }
        if (size < headerSize || buffer.length - offset < size) break;
        boxes.push({
          type: String.fromCharCode(
            buffer[offset + 4], buffer[offset + 5],
            buffer[offset + 6], buffer[offset + 7]),
          bytes: buffer.subarray(offset, offset + size),
        });
        offset += size;
      }
      buffer = buffer.subarray(offset);

      // A fragment is one moof plus everything up to the next moof. Anything
      // before the first moof (ftyp + moov) is the init segment: it must be
      // appended too, or the decoder never learns the track layout and the
      // video stays black.
      const segments = [];
      let current = [];
      for (const box of boxes) {
        if (box.type === 'moof' && current.length) {
          segments.push(concat(current));
          current = [];
        }
        current.push(box.bytes);
      }
      if (current.length) {
        const tail = current[current.length - 1];
        const tailType = String.fromCharCode(tail[4], tail[5], tail[6], tail[7]);
        const hasMoof = current.some((b) => b.length > 8
          && String.fromCharCode(b[4], b[5], b[6], b[7]) === 'moof');
        // Emit a finished fragment, or the complete init segment on its own.
        if (tailType === 'mdat' || !hasMoof) {
          segments.push(concat(current));
        } else {
          // Still mid-fragment: carry these boxes into the next chunk.
          buffer = concat([...current, buffer]);
        }
      }
      return segments;
    };
  }

  function concat(parts) {
    const total = parts.reduce((sum, part) => sum + part.length, 0);
    const out = new Uint8Array(total);
    let at = 0;
    for (const part of parts) {
      out.set(part, at);
      at += part.length;
    }
    return out;
  }

  function playWithMse(base) {
    return new Promise((resolve, reject) => {
      const ms = new MediaSource();
      const objectUrl = URL.createObjectURL(ms);
      video.src = objectUrl;

      ms.addEventListener('sourceopen', async () => {
        let sourceBuffer;
        try {
          sourceBuffer = ms.addSourceBuffer('video/mp4; codecs="avc1.640028"');
        } catch (err) {
          reject(new Error('This browser cannot decode the stream.'));
          return;
        }

        // Keep the buffer short so playback stays near live.
        const TRIM_AT = 6;
        const TRIM_TO = 2;
        const trim = () => {
          if (sourceBuffer.updating || ms.readyState !== 'open') return;
          const buffered = sourceBuffer.buffered;
          if (!buffered.length) return;
          const start = buffered.start(0);
          const end = buffered.end(buffered.length - 1);
          if (end - start > TRIM_AT) {
            try { sourceBuffer.remove(start, start + (end - start - TRIM_TO)); } catch {}
          }
          // Follow the live edge.
          if (video.currentTime < end - 1.2) {
            video.currentTime = end - 0.4;
          }
        };
        sourceBuffer.addEventListener('updateend', trim);

        const queue = [];
        const pump = () => {
          if (sourceBuffer.updating || !queue.length) return;
          try {
            sourceBuffer.appendBuffer(queue.shift());
          } catch (err) {
            reject(new Error('Stream buffer failed.'));
          }
        };
        sourceBuffer.addEventListener('updateend', pump);

        try {
          const res = await fetch(`${base}/screen?fps=30&width=1920&bitrate=8M`, { cache: 'no-store' });
          if (!res.ok) throw new Error(`Bridge returned ${res.status}`);
          const reader = res.body.getReader();
          const push = createBoxSplitter();
          resolve();
          for (;;) {
            const { done, value } = await reader.read();
            if (done) break;
            for (const segment of push(value)) queue.push(segment);
            pump();
          }
        } catch (err) {
          reject(err);
        }
      }, { once: true });
    });
  }

  // Fallback for browsers without MSE: let the video element download it.
  function playDirect(base) {
    video.src = `${base}/screen?fps=30&width=1920&bitrate=8M`;
    video.play().catch(() => {});
    return Promise.resolve();
  }

  // ------------------------------------------------------------ input
  function openInput(base) {
    const wsBase = base.replace(/^http/, 'ws');
    try {
      inputSocket = new WebSocket(`${wsBase}/screen-input`);
    } catch { return; }
    inputSocket.addEventListener('open', () => {
      setStatus('Connected', 'ok');
    });
    inputSocket.addEventListener('close', () => { inputSocket = null; });
    inputSocket.addEventListener('error', () => { inputSocket = null; });
  }

  function send(command) {
    if (inputSocket && inputSocket.readyState === WebSocket.OPEN) {
      inputSocket.send(JSON.stringify(command));
    }
  }

  // Map a pointer position on the video to normalized screen coordinates.
  function toScreen(event) {
    const rect = video.getBoundingClientRect();
    const vw = video.videoWidth || 16;
    const vh = video.videoHeight || 9;
    const scale = Math.min(rect.width / vw, rect.height / vh);
    const dw = vw * scale;
    const dh = vh * scale;
    const left = rect.left + (rect.width - dw) / 2;
    const top = rect.top + (rect.height - dh) / 2;
    const x = (event.clientX - left) / dw;
    const y = (event.clientY - top) / dh;
    return {
      x: Math.min(Math.max(x, 0), 1),
      y: Math.min(Math.max(y, 0), 1),
      inside: x >= 0 && x <= 1 && y >= 0 && y <= 1,
    };
  }

  video.addEventListener('pointerdown', (e) => {
    e.preventDefault();
    const p = toScreen(e);
    if (!p.inside) return;
    video.setPointerCapture?.(e.pointerId);
    send({ type: 'down', x: p.x, y: p.y, button: e.button === 2 ? 'right' : 'left' });
  });

  video.addEventListener('pointermove', (e) => {
    const p = toScreen(e);
    if (!p.inside) return;
    send({ type: 'move', x: p.x, y: p.y });
  });

  video.addEventListener('pointerup', (e) => {
    const p = toScreen(e);
    send({ type: 'up', x: p.x, y: p.y, button: e.button === 2 ? 'right' : 'left' });
  });

  video.addEventListener('wheel', (e) => {
    e.preventDefault();
    send({ type: 'scroll', dy: e.deltaY > 0 ? -1 : 1 });
  }, { passive: false });

  video.addEventListener('contextmenu', (e) => e.preventDefault());

  // Keyboard: forward printable keys and common control keys.
  const SPECIAL = {
    Enter: 36, Escape: 53, Backspace: 51, Tab: 48, ' ': 49,
    ArrowLeft: 123, ArrowRight: 124, ArrowDown: 125, ArrowUp: 126,
    Delete: 117, Home: 115, End: 119, PageUp: 116, PageDown: 121,
  };
  document.addEventListener('keydown', (e) => {
    if (!started) return;
    const code = SPECIAL[e.key];
    if (code !== undefined) {
      e.preventDefault();
      send({ type: 'key', code });
    } else if (e.key.length === 1 && !e.metaKey && !e.ctrlKey) {
      send({ type: 'text', text: e.key });
    }
  });

  // ------------------------------------------------------------ chrome
  function showToolbar() {
    toolbar.classList.remove('idle');
    clearTimeout(idleTimer);
    idleTimer = setTimeout(() => toolbar.classList.add('idle'), 2600);
  }

  ['pointermove', 'pointerdown', 'keydown'].forEach((name) => {
    document.addEventListener(name, showToolbar, { passive: true });
  });

  $('btnFull').addEventListener('click', async () => {
    try {
      if (document.fullscreenElement) await document.exitFullscreen();
      else await document.documentElement.requestFullscreen();
    } catch {}
  });

  $('btnStop').addEventListener('click', () => {
    location.reload();
  });

  // ------------------------------------------------------------ start
  // Show which macOS permissions are still missing, before the user starts.
  async function showPermissions(base) {
    const perms = $('perms');
    try {
      const res = await fetch(`${base}/screen/permissions`, { cache: 'no-store' });
      if (!res.ok) return;
      const info = await res.json();
      const rows = [
        ['Screen Recording', info.screenRecording],
        ['Accessibility', info.accessibility],
      ];
      perms.innerHTML = rows.map(([name, ok]) =>
        `<div class="row"><span class="dot ${ok ? 'ok' : 'bad'}"></span>` +
        `${name}${ok ? '' : ' — needs approval on the Mac'}</div>`).join('');
      perms.classList.add('show');
      if (!info.accessibility) {
        setStatus('Enable Accessibility on your Mac to control it from here.', 'err');
      }
    } catch {}
  }

  async function start() {
    const base = urlInput.value.trim().replace(/\/$/, '');
    if (!base) { setStatus('Enter the bridge address.', 'err'); return; }
    localStorage.setItem('webscrcpy.screenBase', base);

    $('btnStart').disabled = true;
    setStatus('Connecting…');

    try {
      // Fail fast with a useful message if the bridge is not reachable.
      const health = await fetch(`${base}/devices`, { cache: 'no-store' })
        .catch(() => null);
      if (!health) throw new Error(
        'Cannot reach the bridge. Is the cable connected and the helper running?');

      openInput(base);
      if (supportsMse()) await playWithMse(base);
      else await playDirect(base);

      video.classList.remove('hidden');
      overlay.classList.add('gone');
      started = true;
      await video.play().catch(() => {});
      setStatus('Connected', 'ok');
      showToolbar();
      // Best effort fullscreen (needs a user gesture; the click above counts).
      document.documentElement.requestFullscreen?.().catch(() => {});
    } catch (err) {
      $('btnStart').disabled = false;
      setStatus(err.message || 'Could not start the stream.', 'err');
    }
  }

  $('btnStart').addEventListener('click', start);
  urlInput.addEventListener('keydown', (e) => { if (e.key === 'Enter') start(); });

  // Check permissions on load so the user knows before tapping Start.
  showPermissions(urlInput.value.trim().replace(/\/$/, ''));

  // ------------------------------------------------------------ stats
  setInterval(() => {
    if (!started) return;
    const v = video;
    const buffered = v.buffered.length ? v.buffered.end(v.buffered.length - 1) : 0;
    const lag = buffered ? Math.max(0, buffered - v.currentTime) : 0;
    const fps = v.getVideoPlaybackQuality?.().totalVideoFrames || 0;
    statsEl.textContent = `${fps}f · ${lag.toFixed(1)}s buffer`;
  }, 1000);
})();
</script>
</body>
</html>
SECOND_SCREEN_PAGE_EOF

cat << 'SECOND_SCREEN_STREAM_EOF' > "$INSTALL_DIR/second-screen-stream.py"
#!/usr/bin/env python3
"""
Stream this Mac's screen as fragmented MP4 on stdout for WebScrcpy's
second-screen mode. wifi-bridge.mjs pipes the output to the browser.

  python3 second-screen-stream.py --fps 30 --width 1920 --bitrate 8M

Two capture backends:
  --source screen   the Mac's display (default)
  --source camera   any AVFoundation device, useful for testing the pipe

Uses ffmpeg's avfoundation input with VideoToolbox hardware encoding, so the
CPU cost is small. Output is fragmented MP4 (frag_keyframe+empty_moov) which a
browser can play from a MediaSource as the bytes arrive.
"""
import argparse
import os
import shutil
import signal
import subprocess
import sys

FFMPEG_CANDIDATES = [
    '/opt/homebrew/bin/ffmpeg',
    '/usr/local/bin/ffmpeg',
    os.path.expanduser('~/homebrew/bin/ffmpeg'),
    '/usr/bin/ffmpeg',
]


def find_ffmpeg():
    for path in FFMPEG_CANDIDATES:
        if os.path.isfile(path) and os.access(path, os.X_OK):
            return path
    found = shutil.which('ffmpeg')
    if found:
        return found
    raise SystemExit('ffmpeg not found. Install it with: brew install ffmpeg')


def screen_device(ffmpeg):
    """Find the avfoundation index of the Mac's screen."""
    try:
        out = subprocess.run(
            [ffmpeg, '-hide_banner', '-f', 'avfoundation',
             '-list_devices', 'true', '-i', ''],
            capture_output=True, text=True, timeout=15,
        )
    except Exception:
        return None
    for line in out.stderr.splitlines():
        if 'Capture screen' not in line:
            continue
        # Line looks like: [AVFoundation indev @ 0x...] [2] Capture screen 0
        # so the device index is in the LAST bracketed group.
        head, _, _ = line.partition('Capture screen')
        digits = head.rstrip().rsplit('[', 1)[-1].rstrip(']').strip()
        if digits.isdigit():
            return digits
    return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--source', default='screen', choices=['screen', 'camera'])
    ap.add_argument('--device', default=None, help='avfoundation index')
    ap.add_argument('--fps', type=int, default=30)
    ap.add_argument('--width', type=int, default=1920)
    ap.add_argument('--bitrate', default='8M')
    ap.add_argument('--codec', default='h264', choices=['h264', 'hevc'])
    args = ap.parse_args()

    ffmpeg = find_ffmpeg()
    device = args.device
    if device is None:
        device = screen_device(ffmpeg) if args.source == 'screen' else '0'
    if device is None:
        raise SystemExit(
            'Could not find the screen capture device. Grant Screen Recording '
            'permission to your terminal (System Settings -> Privacy & Security '
            '-> Screen Recording), then run this again.')

    encoder = 'h264_videotoolbox' if args.codec == 'h264' else 'hevc_videotoolbox'
    # scale=W:-2 keeps the aspect ratio and an even height for yuv420p.
    # Note: avfoundation applies a bare -pix_fmt to the *input* device and then
    # fails with "Selected pixel format (yuv420p) is not supported by the input
    # device". Converting in the filter chain avoids that entirely.
    cmd = [
        ffmpeg, '-hide_banner', '-loglevel', 'error',
        '-f', 'avfoundation',
        '-capture_cursor', '1',
        '-framerate', str(args.fps),
        '-i', f'{device}:none',
        '-vf', f'scale={args.width}:-2:flags=bilinear,format=yuv420p',
        '-c:v', encoder,
        '-b:v', args.bitrate,
        # Force a keyframe once a second. Without this VideoToolbox rarely emits
        # one, so frag_keyframe would hand the browser a single huge fragment and
        # playback would only start after several seconds.
        '-force_key_frames', 'expr:gte(t,n_forced*1)',
        '-g', str(args.fps * 2),
        # frag_duration cuts fragments on a timer as well as at keyframes, which
        # is what keeps the browser's first frame arriving quickly.
        '-frag_duration', '250000',
        '-movflags', 'frag_keyframe+empty_moov+default_base_moof',
        '-flush_packets', '1',
        '-f', 'mp4',
        '-',
    ]
    sys.stderr.write('starting: ' + ' '.join(cmd) + '\n')

    # start_new_session puts ffmpeg in its own process group so we can kill the
    # whole group. A plain terminate() can leave ffmpeg alive holding the
    # exclusive AVFoundation screen device, which makes the *next* capture fail
    # with a bogus "Selected pixel format (yuv420p) is not supported" error.
    proc = subprocess.Popen(
        cmd, stdout=sys.stdout.buffer, stderr=sys.stderr, start_new_session=True)

    stopping = False

    def kill_group(sig=signal.SIGTERM):
        try:
            os.killpg(os.getpgid(proc.pid), sig)
        except Exception:
            try:
                proc.send_signal(sig)
            except Exception:
                pass

    def stop(signum, frame):
        nonlocal stopping
        if stopping:
            return
        stopping = True
        kill_group(signal.SIGTERM)

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)

    try:
        proc.wait()
    finally:
        # Always reap the group, even on an unexpected exit path.
        if proc.poll() is None:
            kill_group(signal.SIGKILL)
        else:
            # A SIGTERM'd child that already exited may have left grandchildren.
            kill_group(signal.SIGKILL)


if __name__ == '__main__':
    main()
SECOND_SCREEN_STREAM_EOF

cat << 'SECOND_SCREEN_INPUT_EOF' > "$INSTALL_DIR/second-screen-input.py"
#!/usr/bin/env python3
"""
Inject mouse and keyboard events into macOS for the WebScrcpy second-screen
mode. Called by wifi-bridge.mjs; reads one JSON command per line on stdin.

  {"type":"move","x":0.5,"y":0.5}      normalized 0..1 screen coords
  {"type":"down","button":"left"}
  {"type":"up","button":"left"}
  {"type":"click","x":..,"y":..}
  {"type":"scroll","dy":-3}
  {"type":"key","code":6}              CGKeyCode
  {"type":"text","text":"hello"}

Requires Accessibility permission for the process that owns this binary
(Terminal, or the launchd job's executable). macOS silently drops events
otherwise, so a denied permission looks like "nothing happens".
"""
import ctypes
import ctypes.util
import json
import sys

CG = ctypes.cdll.LoadLibrary(ctypes.util.find_library('ApplicationServices'))

CG.CGEventCreate.restype = ctypes.c_void_p
CG.CGEventCreate.argtypes = [ctypes.c_void_p]
CG.CGEventGetLocation.restype = ctypes.c_void_p
CG.CGEventPost.argtypes = [ctypes.c_uint32, ctypes.c_void_p]
CG.CGEventSetIntegerValueField.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int64]
CG.CGEventSetType.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
CG.CGEventCreateMouseEvent.restype = ctypes.c_void_p
CG.CGEventCreateMouseEvent.argtypes = [
    ctypes.c_void_p, ctypes.c_uint32, ctypes.c_void_p, ctypes.c_uint32]
CG.CGEventCreateKeyboardEvent.restype = ctypes.c_void_p
CG.CGEventCreateKeyboardEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint16, ctypes.c_bool]
CG.CGEventCreateScrollWheelEvent.restype = ctypes.c_void_p
CG.CGEventCreateScrollWheelEvent.argtypes = [
    ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_int32]
CG.CGEventSetFlags.argtypes = [ctypes.c_void_p, ctypes.c_uint64]
CG.AXIsProcessTrusted.restype = ctypes.c_bool


class CGPoint(ctypes.Structure):
    _fields_ = [('x', ctypes.c_double), ('y', ctypes.c_double)]


# Quartz event types
LEFT_DOWN, LEFT_UP = 1, 2
RIGHT_DOWN, RIGHT_UP = 3, 4
MOUSE_MOVED, LEFT_DRAG, RIGHT_DRAG = 5, 6, 7
SCROLL = 22
KEY_DOWN, KEY_UP = 10, 11
TAP = 0  # kCGHIDEventTap

BUTTONS = {
    'left': (LEFT_DOWN, LEFT_UP, 0),
    'right': (RIGHT_DOWN, RIGHT_UP, 1),
    'middle': (1, 2, 2),
}


def screen_size():
    """Return the main display's pixel size via CoreGraphics."""
    CG.CGDisplayPixelsWide.restype = ctypes.c_size_t
    CG.CGDisplayPixelsHigh.restype = ctypes.c_size_t
    CG.CGMainDisplayID.restype = ctypes.c_uint32
    display = CG.CGMainDisplayID()
    return CG.CGDisplayPixelsWide(display), CG.CGDisplayPixelsHigh(display)


WIDTH, HEIGHT = screen_size()


def point(x, y):
    """Convert normalized 0..1 coordinates to absolute screen points."""
    return CGPoint(float(x) * WIDTH, float(y) * HEIGHT)


def post(event):
    if not event:
        return
    CG.CGEventPost(TAP, event)
    CFRelease = CG.CFRelease
    CFRelease.argtypes = [ctypes.c_void_p]
    CFRelease(event)


def mouse_event(kind, pt, button=0):
    p = CGPoint(pt.x, pt.y)
    ev = CG.CGEventCreateMouseEvent(None, kind, ctypes.byref(p), button)
    post(ev)


def handle(cmd):
    kind = cmd.get('type')
    if kind == 'move':
        mouse_event(MOUSE_MOVED, point(cmd.get('x', 0), cmd.get('y', 0)))
    elif kind == 'down':
        _, _, btn = BUTTONS.get(cmd.get('button', 'left'), BUTTONS['left'])
        down, _, _ = BUTTONS.get(cmd.get('button', 'left'), BUTTONS['left'])
        mouse_event(down, point(cmd.get('x', 0), cmd.get('y', 0)), btn)
    elif kind == 'up':
        _, up, btn = BUTTONS.get(cmd.get('button', 'left'), BUTTONS['left'])
        mouse_event(up, point(cmd.get('x', 0), cmd.get('y', 0)), btn)
    elif kind == 'click':
        x, y = cmd.get('x', 0), cmd.get('y', 0)
        pt = point(x, y)
        down, up, btn = BUTTONS.get(cmd.get('button', 'left'), BUTTONS['left'])
        mouse_event(MOUSE_MOVED, pt, btn)
        mouse_event(down, pt, btn)
        mouse_event(up, pt, btn)
    elif kind == 'scroll':
        ev = CG.CGEventCreateScrollWheelEvent(
            None, 1, 1, int(cmd.get('dy', 0)))
        post(ev)
    elif kind == 'key':
        code = int(cmd.get('code', 0))
        flags = int(cmd.get('flags', 0))
        for is_down in (True, False):
            ev = CG.CGEventCreateKeyboardEvent(None, code, is_down)
            if flags:
                CG.CGEventSetFlags(ev, flags)
            post(ev)
    elif kind == 'text':
        # Unicode typing: post each character as a keyboard event pair using
        # the CGEventKeyboardSetUnicodeString path.
        text = str(cmd.get('text', ''))
        CG.CGEventKeyboardSetUnicodeString.argtypes = [
            ctypes.c_void_p, ctypes.c_ulong, ctypes.c_void_p]
        for ch in text:
            for is_down in (True, False):
                ev = CG.CGEventCreateKeyboardEvent(None, 0, is_down)
                buf = ctypes.create_string_buffer(ch.encode('utf-16-le'))
                CG.CGEventKeyboardSetUnicodeString(
                    ev, len(ch.encode('utf-16-le')) // 2, buf)
                post(ev)
    return True


def main():
    if not CG.AXIsProcessTrusted():
        # Report clearly instead of silently doing nothing.
        print(json.dumps({
            'type': 'error',
            'message': 'Accessibility permission is not granted. Enable it for '
                       'this helper in System Settings -> Privacy & Security -> '
                       'Accessibility.',
        }), flush=True)
    print(json.dumps({'type': 'ready', 'width': WIDTH, 'height': HEIGHT}), flush=True)

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            handle(json.loads(line))
        except Exception as exc:  # never die on a malformed command
            print(json.dumps({'type': 'error', 'message': str(exc)}), flush=True)


if __name__ == '__main__':
    main()
SECOND_SCREEN_INPUT_EOF

cat << 'SERVER_B64_EOF' | "$NODE_BIN" -e 'let s=""; process.stdin.on("data",c=>s+=c); process.stdin.on("end",()=>require("fs").writeFileSync(process.argv[1],Buffer.from(s,"base64")))' "$INSTALL_DIR/scrcpy-server-v3.3.3"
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
SERVER_B64_EOF

# The bridge spawns these helpers directly, so they must be executable.
chmod +x "$INSTALL_DIR/second-screen-stream.py" "$INSTALL_DIR/second-screen-input.py" 2>/dev/null || true

# Generate local SSL certs if needed
CERT_DIR="$INSTALL_DIR/wifi-bridge-certs"
mkdir -p "$CERT_DIR"
if [ ! -f "$CERT_DIR/cert.pem" ] || [ ! -f "$CERT_DIR/key.pem" ]; then
    echo "🔒 Generating local SSL certificate for WSS..."
    openssl req -x509 -newkey rsa:2048 -keyout "$CERT_DIR/key.pem" -out "$CERT_DIR/cert.pem" -days 3650 -nodes -subj "/CN=127.0.0.1" -addext "subjectAltName=IP:127.0.0.1,DNS:localhost" >/dev/null 2>&1 || true
fi

# Trust the certificate for this user. Without this, Chrome blocks the
# bridge's https://127.0.0.1:8766 endpoint on HTTPS sites ("Failed to fetch")
# even though the bridge is running, and the Nearby list stays empty.
if [ -f "$CERT_DIR/cert.pem" ]; then
    if security add-trusted-cert -r trustRoot -k "$HOME/Library/Keychains/login.keychain-db" "$CERT_DIR/cert.pem" >/dev/null 2>&1; then
        echo "🔒 Certificate trusted — the browser can now reach the helper."
    else
        echo "⚠️  Could not auto-trust the certificate. If Nearby stays empty, open"
        echo "   https://127.0.0.1:8766 once and click Advanced → Proceed."
    fi
fi

# Setup LaunchAgent background daemon
mkdir -p "$HOME/Library/LaunchAgents"
PLIST_PATH="$HOME/Library/LaunchAgents/com.webscrcpy.wifibridge.plist"

# Remove any other WebScrcpy bridge agents. Older installs used different
# labels (e.g. com.zulhilmi.webscrcpy-bridge); leaving them loaded means two
# bridges race for port 8765 at login and the stale one can win, serving an
# old copy of the code.
for stale in "$HOME"/Library/LaunchAgents/*webscrcpy*.plist; do
    [ -e "$stale" ] || continue
    [ "$stale" = "$PLIST_PATH" ] && continue
    case "$stale" in
        *webscrcpy-bridge.plist|*webscrcpy.wifibridge.plist|*webscrcpy*wifi*.plist)
            echo "🧹 Removing duplicate bridge agent: $(basename "$stale")"
            launchctl unload "$stale" 2>/dev/null || true
            rm -f "$stale"
            ;;
    esac
done

cat << EOF > "$PLIST_PATH"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.webscrcpy.wifibridge</string>
    <key>ProgramArguments</key>
    <array>
        <string>$NODE_BIN</string>
        <string>$INSTALL_DIR/wifi-bridge.mjs</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>WorkingDirectory</key>
    <string>$INSTALL_DIR</string>
    <key>StandardOutPath</key>
    <string>/tmp/webscrcpy-bridge.log</string>
    <key>StandardErrorPath</key>
    <string>/tmp/webscrcpy-bridge.err</string>
</dict>
</plist>
EOF

# Kill any existing bridge process and reload service. The old process must die
# before the new one binds 8765, otherwise the reload silently keeps serving the
# previous (possibly stale) code.
launchctl unload "$PLIST_PATH" 2>/dev/null || true
for pid in $(lsof -ti :8765 -ti :8766 2>/dev/null); do
    kill "$pid" 2>/dev/null || true
done
# Give the sockets a moment to be released before rebinding.
for _ in 1 2 3 4 5 6 7 8 9 10; do
    lsof -ti :8765 >/dev/null 2>&1 || break
    sleep 0.3
done
for pid in $(lsof -ti :8765 2>/dev/null); do
    kill -9 "$pid" 2>/dev/null || true
done
launchctl load -w "$PLIST_PATH"

# Confirm the new bridge actually answers before declaring success.
BRIDGE_OK=""
for _ in 1 2 3 4 5 6 7 8 9 10; do
    if curl -fsS --max-time 2 "http://127.0.0.1:8765/health" >/dev/null 2>&1 \
        || curl -fsS --max-time 2 "http://127.0.0.1:8765/devices" >/dev/null 2>&1; then
        BRIDGE_OK=1
        break
    fi
    sleep 0.5
done

echo ""
echo "=================================================="
if [ -n "$BRIDGE_OK" ]; then
    echo "🎉 WebScrcpy Wi-Fi Bridge is now actively running!"
    echo "It will automatically start whenever your Mac boots."
    echo "You can now return to WebScrcpy and connect wirelessly."
else
    echo "⚠️  The bridge was installed but is not answering on port 8765."
    echo "   Check the log: /tmp/webscrcpy-bridge.err"
    echo "   Try: launchctl unload ~/Library/LaunchAgents/com.webscrcpy.wifibridge.plist"
    echo "        launchctl load -w ~/Library/LaunchAgents/com.webscrcpy.wifibridge.plist"
fi
echo "=================================================="

// Encrypted mailbox. The relay receives an opaque mailbox ID, never the key.
import { randomUUID } from 'node:crypto';

const maxBody = 4_200_000;
const ttl = 86_400;
const idPattern = /^[a-f0-9-]{36}$/;
const storeItem = `
redis.call('ZREMRANGEBYSCORE', KEYS[1], '-inf', ARGV[1] - ARGV[2])
if redis.call('ZCARD', KEYS[1]) >= 20 then return 0 end
redis.call('SET', KEYS[2], ARGV[4], 'EX', ARGV[2])
redis.call('SET', KEYS[3], ARGV[5], 'EX', ARGV[2])
redis.call('ZADD', KEYS[1], ARGV[1], ARGV[3])
redis.call('EXPIRE', KEYS[1], ARGV[2])
return 1`;

export default async function handler(req, res) {
  res.setHeader('Cache-Control', 'no-store');
  const reply = (status, data) => res.status(status).json(data);
  const mailbox = req.headers['x-share-mailbox'];
  if (typeof mailbox !== 'string' || !/^[a-f0-9]{64}$/.test(mailbox)) return reply(400, { message: 'Pair this device first.' });
  const url = process.env.UPSTASH_REDIS_REST_URL;
  const token = process.env.UPSTASH_REDIS_REST_TOKEN;
  if (!url || !token) return reply(503, { message: 'Cloud Share storage has not been configured yet.' });
  async function redis(...args) {
    const r = await fetch(url, {
      method: 'POST', headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
      body: JSON.stringify(args), signal: AbortSignal.timeout(8000),
    });
    const body = await r.json();
    if (!r.ok || body.error) throw new Error('Storage unavailable');
    return body.result;
  }
  const root = `webscrcpy:share:${mailbox}`;
  const index = `${root}:index`;
  const dataKey = (id) => `${root}:data:${id}`;
  const metaKey = (id) => `${root}:meta:${id}`;
  const id = new URL(req.url, 'http://localhost').searchParams.get('id');
  if (id !== null && !idPattern.test(id)) return reply(400, { message: 'Invalid item.' });
  try {
    if (req.method === 'GET' && id) {
      const data = await redis('GET', dataKey(id));
      return data ? reply(200, { data }) : reply(404, { message: 'Item expired or was removed.' });
    }
    if (req.method === 'GET') {
      const ids = await redis('ZREVRANGEBYSCORE', index, '+inf', `(${Math.floor(Date.now() / 1000) - ttl}`);
      const metadata = ids.length ? await redis('MGET', ...ids.map(metaKey)) : [];
      return reply(200, { items: ids.map((id, i) => ({ id, meta: metadata[i] })).filter((x) => x.meta) });
    }
    if (req.method === 'POST' && !id) {
      const chunks = [];
      let size = 0;
      for await (const chunk of req) {
        size += chunk.length;
        if (size > maxBody) return reply(413, { message: 'Cloud Share accepts up to 3 MiB per item.' });
        chunks.push(chunk);
      }
      let body;
      try { body = JSON.parse(Buffer.concat(chunks)); } catch { return reply(400, { message: 'Invalid upload.' }); }
      const valid = (s, max) => typeof s === 'string' && s.length >= 38 && s.length <= max && /^[A-Za-z0-9_-]+$/.test(s);
      if (!valid(body?.meta, 8192) || !valid(body?.data, 4_194_342)) return reply(400, { message: 'Invalid encrypted upload.' });
      const itemId = randomUUID();
      const stored = await redis('EVAL', storeItem, 3, index, dataKey(itemId), metaKey(itemId), Math.floor(Date.now() / 1000), ttl, itemId, body.data, body.meta);
      return stored ? reply(201, { id: itemId }) : reply(409, { message: 'Mailbox is full (20 items). Remove an item to make space.' });
    }
    if (req.method === 'DELETE' && id) {
      await redis('EVAL', "redis.call('DEL', KEYS[2], KEYS[3]); return redis.call('ZREM', KEYS[1], ARGV[1])", 3, index, dataKey(id), metaKey(id), id);
      return reply(200, { ok: true });
    }
    return reply(405, { message: 'Method not allowed.' });
  } catch {
    return reply(503, { message: 'Cloud Share storage is unavailable. Try again later.' });
  }
}

export const config = { api: { bodyParser: false } };

import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { createHmac, randomUUID, timingSafeEqual } from 'node:crypto';
import { createRequire } from 'node:module';
import { Readable } from 'node:stream';
import { pipeline } from 'node:stream/promises';

const root = path.join(os.homedir(), 'Library/Application Support/com.tinycast.app/integrations/opencode-bridge');
const config = JSON.parse(fs.readFileSync(path.join(root, 'config.json'), 'utf8'));
const token = fs.readFileSync(path.join(root, 'auth-token'), 'utf8').trim();
const require = createRequire(import.meta.url);
const YAML = require(config.yamlModule);
const MODEL = 'deepseek-v4.1-flash';
const upstream = 'https://opencode.ai/zen/go/v1/chat/completions';
const maxBody = 4 * 1024 * 1024;
let active = 0;

function authorized(req) {
  const given = Buffer.from(req.headers.authorization || '');
  const expected = Buffer.from(`Bearer ${token}`);
  return given.length === expected.length && timingSafeEqual(given, expected);
}

function json(res, code, value) {
  res.writeHead(code, { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' });
  res.end(JSON.stringify(value));
}

function fail(res, code, message) {
  if (!res.headersSent) json(res, code, { error: { type: 'tinycast_bridge_error', message } });
  else res.end();
}

function sessionID(req, body) {
  const user = body.messages.find(m => m.role === 'user');
  const system = body.messages.find(m => m.role === 'system' || m.role === 'developer');
  const seed = req.headers['x-tinycast-session'] || JSON.stringify([system?.content, user?.content]);
  return `tinycast-${createHmac('sha256', token).update(String(seed)).digest('hex').slice(0, 32)}`;
}

async function readBody(req) {
  const chunks = [];
  let length = 0;
  for await (const chunk of req) {
    length += chunk.length;
    if (length > maxBody) throw new Error('body-limit');
    chunks.push(chunk);
  }
  return JSON.parse(Buffer.concat(chunks).toString('utf8'));
}

const server = http.createServer(async (req, res) => {
  if (req.url === '/health' && req.method === 'GET') {
    return json(res, 200, { ok: true, model: MODEL, service: 'tinycast-opencode-bridge' });
  }
  if (!authorized(req)) return fail(res, 401, '本机适配服务的凭据不匹配。');
  if (req.url === '/v1/models' && req.method === 'GET') {
    return json(res, 200, { object: 'list', data: [{ id: MODEL, object: 'model', owned_by: 'opencode-go' }] });
  }
  if (req.url !== '/v1/chat/completions' || req.method !== 'POST') return fail(res, 404, '接口不存在。');
  if (active >= 8) return fail(res, 429, '请求较多，请稍后重试。');
  active++;
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 120_000);
  const closed = () => { if (!res.writableEnded) controller.abort(); };
  res.once('close', closed);
  try {
    const body = await readBody(req);
    if (body.model !== MODEL || !Array.isArray(body.messages) || body.messages.length === 0) {
      return fail(res, 400, '请选择 deepseek-v4.1-flash，并提供对话内容。');
    }
    const credentials = YAML.parse(fs.readFileSync(path.join(os.homedir(), '.dsh/.credentials.yaml'), 'utf8'));
    const key = credentials.refs?.OPENCODE_API_KEY;
    if (typeof key !== 'string' || key.length < 12) return fail(res, 503, 'DSH 中未找到可用的 OpenCode API 凭据。');
    const response = await fetch(upstream, {
      method: 'POST', signal: controller.signal, redirect: 'error',
      headers: {
        Authorization: `Bearer ${key}`, 'Content-Type': 'application/json',
        Accept: body.stream ? 'text/event-stream' : 'application/json',
        'x-opencode-session': sessionID(req, body),
        'x-opencode-request': randomUUID(), 'User-Agent': 'Tinycast-DSH-Integration/1.0'
      },
      body: JSON.stringify(body)
    });
    if (!response.ok) {
      await response.body?.cancel();
      return fail(res, response.status, `OpenCode Go 返回 HTTP ${response.status}，请检查订阅额度、模型可用性或网络。`);
    }
    res.writeHead(200, {
      'Content-Type': body.stream ? 'text/event-stream; charset=utf-8' : 'application/json; charset=utf-8',
      'Cache-Control': 'no-store', 'X-Accel-Buffering': 'no'
    });
    if (response.body) await pipeline(Readable.fromWeb(response.body), res);
    else res.end();
  } catch (error) {
    if (controller.signal.aborted) fail(res, 504, '请求超时或已取消。');
    else if (error.message === 'body-limit') fail(res, 413, '请求超过 4 MB，请减少附件或文字。');
    else if (error instanceof SyntaxError) fail(res, 400, '请求或 DSH 凭据格式不正确。');
    else fail(res, 502, '无法连接 OpenCode Go，请检查网络或 DSH 的凭据配置。');
  } finally {
    clearTimeout(timeout);
    res.off('close', closed);
    active--;
  }
});

server.requestTimeout = 130_000;
server.headersTimeout = 15_000;
server.listen(18904, '127.0.0.1');
server.on('error', error => { console.error(`Tinycast bridge: ${error.code || 'startup-failed'}`); process.exit(1); });
for (const signal of ['SIGTERM', 'SIGINT']) process.on(signal, () => server.close(() => process.exit(0)));

// Yönetim paneli testleri için sahte API + sahte SSE. İstekler sayılır; canlı API'ye gidilmez.
// root: sunulacak web klasörü (ölçüm için eski bir sürümün kopyası da verilebilir).
import http from 'node:http';
import { readFile } from 'node:fs/promises';
import { existsSync } from 'node:fs';
import { extname, join, normalize } from 'node:path';
import { fileURLToPath } from 'node:url';
import puppeteer from 'puppeteer-core';

export const CHROME = process.env.CHROME_PATH || [
  'C:/Program Files/Google/Chrome/Application/chrome.exe',
  '/usr/bin/google-chrome', '/usr/bin/chromium', '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
].find((p) => existsSync(p));
const WEB = fileURLToPath(new URL('..', import.meta.url));
const TYPES = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.css': 'text/css; charset=utf-8' };
export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

export function record(id, over = {}) {
  return {
    id, licensePlate: '34TST' + String(id).padStart(3, '0'), street: 'CUMHURIYET', zone: { id: 1, zoneName: 'Örnek Bölüm' },
    entryTime: '2026-11-26T09:10:00', exitTime: '2026-11-26T11:25:00', vehicleType: 'SMALL', fee: 10, status: 'PAID',
    paymentMethod: 'CASH', debtPaid: false, collectedByUsername: 'memur1', foreignPlate: false, foreignCountryCode: null, ...over,
  };
}

// Varsayılan sahte veri; testler state'i doğrudan değiştirir. fail: yol -> { status, body, headers } | null
export function freshState() {
  return {
    records: [record(1)],
    years: [], income: [],
    open: { totalDebt: 0, content: [], totalElements: 0, totalPages: 0 }, // null: eski sunucu (404)
    spots: [], shifts: [], cancelled: [], tariffs: [], tariffCurrent: {}, vehicleTypes: [], streets: [],
    fail: {}, delay: {}, missed: [], // missed: yalnız /api/sync?since= ile gelen olaylar
  };
}

export async function startFake(root = WEB) {
  const fake = { state: freshState(), log: [], streams: [], version: 1 };
  const json = (res, body, status = 200, headers = {}) => {
    res.writeHead(status, { 'Content-Type': 'application/json', ...headers });
    res.end(JSON.stringify(body));
  };

  const api = (u) => {
    const s = fake.state, p = u.pathname;
    switch (p) {
      case '/api/sync': {
        const since = u.searchParams.get('since');
        return [{ version: fake.version, events: since ? s.missed.filter((e) => e.version > Number(since)) : [], hasMore: false }];
      }
      case '/api/events/ticket': return [{ ticket: 't' }];
      case '/api/parking/spots': return [s.spots];
      case '/api/parking/bi/income-by-type/details': return [s.income];
      case '/api/parking/bi/income-summary': return [{ daily: 100, weekly: 200, monthly: 300, yearly: 400 }];
      case '/api/parking/bi/last-records': return [s.records];
      case '/api/parking/bi/shifts': return [s.shifts];
      case '/api/admin/fiscal-years': return [s.years];
      case '/api/admin/tariffs': return [s.tariffs];
      case '/api/tariff/current': return [s.tariffCurrent];
      case '/api/license/status': return [{ state: 'ACTIVE', daysLeft: 200 }];
      case '/api/admin/records/cancelled': return [{ content: s.cancelled, totalElements: s.cancelled.length, totalPages: 1 }];
      case '/api/admin/vehicle-types': return [s.vehicleTypes];
      case '/api/streets': return [s.streets];
      case '/api/admin/notifications': return [{ items: [], unread: 0 }];
      case '/api/admin/runaways/open': {
        if (!s.open) return [{ error: 'Kaynak bulunamadı.', code: 'NOT_FOUND' }, 404];
        const size = Number(u.searchParams.get('size')), page = Number(u.searchParams.get('page'));
        return [{ ...s.open, page, size, content: s.open.content.slice(page * size, page * size + size),
          totalPages: Math.ceil(s.open.content.length / size) }];
      }
      default: return [{ error: 'Kaynak bulunamadı.', code: 'NOT_FOUND' }, 404];
    }
  };

  const server = http.createServer(async (req, res) => {
    const u = new URL(req.url, 'http://x');
    if (!u.pathname.startsWith('/api/')) {
      try {
        const body = await readFile(join(root, normalize(u.pathname)));
        res.writeHead(200, { 'Content-Type': TYPES[extname(u.pathname)] || 'application/octet-stream', 'Cache-Control': 'no-store' });
        return res.end(body);
      } catch { res.writeHead(404); return res.end(); }
    }
    const entry = { path: u.pathname, search: u.search, at: Date.now(), done: 0 };
    fake.log.push(entry);
    res.on('finish', () => { entry.done = Date.now(); });
    if (u.pathname === '/api/events') {
      res.writeHead(200, { 'Content-Type': 'text/event-stream', 'Cache-Control': 'no-cache' });
      res.write(`event: HELLO\ndata: ${JSON.stringify({ userId: 1, version: fake.version })}\n\n`);
      fake.streams.push(res);
      req.on('close', () => { fake.streams = fake.streams.filter((x) => x !== res); });
      return;
    }
    const early = u.pathname === '/api/sync' ? api(u) : null; // yanıt isteğin geldiği andaki durumu taşır
    if (fake.state.delay[u.pathname]) await sleep(fake.state.delay[u.pathname]);
    const f = fake.state.fail[u.pathname];
    if (f) return json(res, f.body || { error: 'Sunucu hatası (test).', code: 'INTERNAL_ERROR' }, f.status || 500, f.headers || {});
    if (u.pathname === '/api/admin/reports/records') {
      res.writeHead(200, { 'Content-Type': 'application/octet-stream', 'Content-Disposition': 'attachment; filename="kayitlar-test.xlsx"' });
      return res.end('test');
    }
    if (req.method === 'POST' && /\/api\/admin\/fiscal-years\/\d+\/archive$/.test(u.pathname)) return json(res, {});
    const [body, status] = early || api(u);
    json(res, body, status || 200);
  });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  fake.base = `http://127.0.0.1:${server.address().port}`;

  fake.push = (type, payload = {}) => {
    fake.version++;
    const data = JSON.stringify({ type, version: fake.version, payload });
    fake.streams.forEach((r) => r.write(`event: ${type}\ndata: ${data}\n\n`));
  };
  fake.heartbeat = () => fake.streams.forEach((r) => r.write(`event: HEARTBEAT\ndata: ${JSON.stringify({ version: fake.version })}\n\n`));
  // from'dan sonraki isteklerden yolu re ile eşleşenler
  fake.hits = (re, from = 0) => fake.log.slice(from).filter((e) => re.test(e.path));
  // Araç olayının tetikleyebildiği veri istekleri (bilet, sync ve bildirim hariç)
  fake.dataHits = (from = 0) => fake.hits(/^\/api\/(parking\/(spots|bi\/)|admin\/(runaways|records|fiscal-years|tariffs)|license|tariff\/)/, from);
  fake.close = () => { fake.streams.forEach((r) => r.end()); server.closeAllConnections(); server.close(); };

  fake.browser = await puppeteer.launch({ executablePath: CHROME, headless: true, args: ['--no-first-run', '--no-proxy-server'] });

  // cdn: false -> dış istekler engellenir (ve kaydedilir); true -> gerçek CDN
  fake.open = async (hash = '', { cdn = false, width = 1280, height = 900, ready = true, state } = {}) => {
    fake.state = Object.assign(freshState(), state);
    fake.log.length = 0;
    const context = await fake.browser.createBrowserContext();
    const page = await context.newPage();
    await page.setViewport({ width, height });
    page.external = [];
    page.errors = [];
    page.on('pageerror', (e) => page.errors.push(e.message));
    if (!cdn) {
      await page.setRequestInterception(true);
      page.on('request', (r) => {
        if (r.url().startsWith(fake.base) || r.url().startsWith('data:') || r.url().startsWith('blob:')) return r.continue();
        page.external.push(r.url());
        r.abort();
      });
    }
    await page.evaluateOnNewDocument(() => {
      if (sessionStorage.getItem('seeded')) return;
      sessionStorage.setItem('seeded', '1');
      localStorage.setItem('token', 'test-secret-token'); localStorage.setItem('role', 'ADMIN'); localStorage.setItem('username', 'yonetici');
    });
    await page.evaluateOnNewDocument(() => {
      // Gizli sekme taklidi: window.__hide(true/false)
      let hidden = false;
      Object.defineProperty(document, 'visibilityState', { get: () => (hidden ? 'hidden' : 'visible') });
      window.__hide = (h) => { hidden = h; document.dispatchEvent(new Event('visibilitychange')); };
    });
    await page.goto(`${fake.base}/admin-panel.html?api=${fake.base}${hash}`, { waitUntil: 'domcontentloaded' });
    if (ready) {
      await page.waitForFunction('typeof sessionReady !== "undefined" && sessionReady && !!live.es', { timeout: 20000 });
      await sleep(1200);
    }
    page.done = () => context.close();
    return page;
  };
  fake.stop = async () => { await fake.browser.close(); fake.close(); };
  return fake;
}

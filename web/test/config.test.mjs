// config.js API adresi seçimi: saf fonksiyon (node) ve gerçek sayfalar (sistemdeki Chrome).
// Dış ağa çıkılmaz: tarayıcıda yerel test sunucusu dışındaki bütün adlar çözümsüz bırakılır.
import { test, before, after } from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import { readFileSync, existsSync } from 'node:fs';
import puppeteer from 'puppeteer-core';
import { start } from './sunucu.mjs';

const PROD = 'https://bilpark-api-rtdl.onrender.com';
const DEMO = 'http://localhost:8081';
const SRC = readFileSync(new URL('../config.js', import.meta.url), 'utf8');

// config.js'i verilen sayfa adresiyle, tarayıcıdaki gibi çalıştırır
function baseFor(href, preset) {
  const { protocol, hostname, search } = new URL(href);
  const window = { location: { protocol, hostname, search }, BILPARK_API_BASE: preset };
  return vm.runInNewContext(SRC + '\n;CONFIG.BASE_URL', { window, URL, URLSearchParams });
}
const withApi = (page, api) => baseFor(page + '?api=' + encodeURIComponent(api));

test('yayındaki sayfa: adres sabit, ?api= ve BILPARK_API_BASE yok sayılır', () => {
  for (const page of ['https://panel.example.com/admin-panel.html', 'https://ornek.github.io/web/customer-payment.html']) {
    assert.equal(baseFor(page), PROD);
    for (const api of ['https://api.example.com', 'http://localhost:8080', 'http://192.168.1.5:8081']) {
      assert.equal(withApi(page, api), PROD, page + ' ' + api);
      assert.equal(baseFor(page, api), PROD, page + ' ' + api);
    }
    assert.equal(baseFor(page + '#api=http://localhost:8080'), PROD);
  }
});

test('yerel ağ IP\'sine benzeyen adlar ve genel IP\'ler yerel sayılmaz', () => {
  for (const host of ['10.example.com', '192.168.example.com', '172.16.example.com', '10.0.0.1.example.com',
    'localhost.example.com', '127.0.0.1.example.com', '172.15.0.1', '172.32.0.1', '192.169.1.1', '11.0.0.1', '8.8.8.8']) {
    assert.equal(withApi(`http://${host}/admin-panel.html`, 'http://localhost:8080'), PROD, host);
  }
});

test('yerel sayfa: ?api= yoksa demo backend', () => {
  for (const page of ['http://localhost:5500/', 'http://127.0.0.1:5500/', 'http://[::1]:5500/', 'file:///C:/web/admin-panel.html']) {
    assert.equal(baseFor(page), DEMO, page);
  }
  for (const ip of ['10.0.0.7', '172.16.0.7', '172.31.255.7', '192.168.1.7']) {
    assert.equal(baseFor(`http://${ip}:5500/admin-panel.html`), `http://${ip}:8081`);
  }
});

test('yerel sayfa: yerel ?api= kullanılır, sondaki / atılır', () => {
  for (const page of ['http://localhost:5500/', 'http://127.0.0.1:5500/', 'http://[::1]:5500/', 'http://192.168.1.7:5500/', 'file:///C:/web/admin-panel.html']) {
    assert.equal(withApi(page, 'http://localhost:8080'), 'http://localhost:8080', page);
  }
  const page = 'http://localhost:5500/admin-panel.html';
  assert.equal(baseFor(page + '?api=http://localhost:8080'), 'http://localhost:8080', 'belgedeki kodlanmamış yazım');
  assert.equal(withApi(page, 'http://192.168.1.5:8082//'), 'http://192.168.1.5:8082');
  assert.equal(withApi(page, 'http://[::1]:8080/'), 'http://[::1]:8080');
  assert.equal(baseFor(page + '?api=http://localhost:8080', 'http://127.0.0.1:9090/'), 'http://127.0.0.1:9090', 'BILPARK_API_BASE önceliklidir');
});

test('yerel sayfa: bozuk ya da yerel olmayan değer yok sayılır', () => {
  for (const api of ['', 'x', 'localhost:8080', '//localhost:8080', 'http://', 'http://:80', 'http://localhost:99999', 'ftp://localhost/',
    'javascript:alert(1)', ' http://localhost:8080', 'https://api.example.com', 'http://10.example.com', 'http://999.1.1.1', 'http://8.8.8.8',
    'http://localhost@api.example.com', 'http://localhost:8080@api.example.com', 'http://localhost.example.com', 'http://a:b@localhost:8080',
    'http://api.example.com\\@localhost', 'http://localhost:8080/?x=', 'http://localhost:8080/#x']) {
    assert.equal(withApi('http://localhost:5500/', api), DEMO, JSON.stringify(api));
    assert.equal(baseFor('http://localhost:5500/', api), DEMO, 'BILPARK_API_BASE ' + JSON.stringify(api));
  }
  assert.equal(baseFor('http://localhost:5500/', { href: 'http://localhost:8080' }), DEMO, 'metin olmayan değer');
});

// ---- Gerçek sayfalar ----
const CHROME = process.env.CHROME_PATH || [
  'C:/Program Files/Google/Chrome/Application/chrome.exe',
  '/usr/bin/google-chrome', '/usr/bin/chromium', '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
].find((p) => existsSync(p));
let srv, base, port, browser;

before(async () => {
  ({ server: srv, base } = await start(0));
  port = new URL(base).port;
  browser = await puppeteer.launch({
    executablePath: CHROME, headless: true,
    args: ['--no-first-run', '--no-proxy-server', '--host-resolver-rules=MAP panel.example.com 127.0.0.1, MAP 10.example.com 127.0.0.1, MAP * ~NOTFOUND, EXCLUDE 127.0.0.1'],
  });
});
after(async () => {
  if (browser) await browser.close();
  srv?.closeAllConnections?.();
  srv?.close();
});

// Sayfayı açar, eylemi yapar ve /api/ isteklerinin gittiği kaynakları döndürür
async function apiOrigins(url, act, { token = null } = {}) {
  const context = await browser.createBrowserContext();
  try {
    const page = await context.newPage();
    const origins = [];
    page.on('request', (r) => { const u = new URL(r.url()); if (u.pathname.startsWith('/api/')) origins.push(u.origin); });
    if (token) await page.evaluateOnNewDocument((t) => { localStorage.setItem('token', t); localStorage.setItem('role', 'ADMIN'); }, token);
    await page.goto(url, { waitUntil: 'domcontentloaded' });
    if (act) await act(page);
    for (let i = 0; i < 100 && !origins.length; i++) await new Promise((r) => setTimeout(r, 100));
    return { origins: [...new Set(origins)], base: await page.evaluate(() => CONFIG.BASE_URL) };
  } finally { await context.close(); }
}
const login = async (page) => {
  await page.waitForSelector('#loginUsername', { visible: true });
  await page.type('#loginUsername', 'yonetici1');
  await page.type('#loginPassword', 'test-secret-parola');
  await page.click('#btnLogin');
};

for (const host of ['panel.example.com', '10.example.com']) {
  test(`tarayıcı, ${host}: sabit API adresi kullanılır`, async () => {
    const q = '?api=' + encodeURIComponent(base);
    const site = `http://${host}:${port}`;
    const expected = { origins: [PROD], base: PROD };
    assert.deepEqual(await apiOrigins(`${site}/admin-panel.html${q}`, login), expected);
    assert.deepEqual(await apiOrigins(`${site}/admin-panel.html${q}`, null, { token: 'test-secret-token' }), expected);
    assert.deepEqual(await apiOrigins(`${site}/customer-payment.html${q}&plate=34ABC123`), expected);
  });
}

test('tarayıcı, yerel sayfa: ?api= ile verilen yerel adres kullanılır', async () => {
  const q = '?api=' + encodeURIComponent(base);
  const expected = { origins: [base], base };
  assert.deepEqual(await apiOrigins(`${base}/admin-panel.html${q}`, login), expected);
  assert.deepEqual(await apiOrigins(`${base}/customer-payment.html${q}&plate=34ABC123`), expected);
});

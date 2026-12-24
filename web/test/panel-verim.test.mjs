// Panelin yalnız bakılan veriyi çekmesi, para toplamlarını sunucudan alması ve bayat veriyi söylemesi.
// Sahte API + sahte SSE (panel-sahte.mjs), sistemdeki Chrome. Canlı API'ye gidilmez.
import { test, before, after } from 'node:test';
import assert from 'node:assert/strict';
import { startFake, record, sleep } from './panel-sahte.mjs';

let fake;
before(async () => { fake = await startFake(); });
after(async () => { if (fake) await fake.stop(); });

const HISTORY = /\/bi\/last-records$/;
const OPEN = /\/admin\/runaways\/open$/;
const text = (page, sel) => page.$eval(sel, (e) => e.textContent.replace(/\s+/g, ' ').trim());
const go = (page, name) => page.evaluate((n) => { location.hash = n; }, name);
const waitFor = async (cond, ms = 15000) => {
  for (const end = Date.now() + ms; Date.now() < end;) { if (await cond()) return true; await sleep(100); }
  return false;
};
const names = (hits) => hits.map((h) => h.path.split('/').slice(-2).join('/')).sort();

const today = () => {
  const d = new Date();
  return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`;
};
const PAST = { id: 1, label: 'Geçmiş', startDate: '2025-01-01', endDate: '2025-12-31' };
const current = () => ({ id: 2, label: 'Bugünlü', startDate: today().slice(0, 4) + '-01-01', endDate: today() });
const LONG = { id: 3, label: 'Uzun', startDate: '2024-01-01', endDate: '2025-12-31' };
const selectPeriod = async (page, id) => { await page.select('#fiscalYearSelect', String(id)); await sleep(800); };

// ---- Ölçüt 1 ----

test('genel bakış: ardışık çıkışlarda araç listesi her turda, ağır özetler 30 sn\'de bir; istek yarıdan az', async () => {
  const page = await fake.open('');
  const from = fake.log.length;
  const EVENTS = 6;
  for (let i = 0; i < EVENTS; i++) { fake.push('VEHICLE_EXITED'); await sleep(4400); }
  const hits = fake.dataHits(from);
  assert.equal(fake.hits(/\/parking\/spots$/, from).length, EVENTS, 'araç listesi her olayda tazelenir');
  for (const re of [/\/income-summary$/, /\/income-by-type\/details$/, /\/bi\/shifts$/]) {
    assert.equal(fake.hits(re, from).length, 1, `${re} 30 sn içinde bir kez`);
  }
  assert.equal(fake.hits(HISTORY, from).length, 0, 'genel bakış kayıtları çekmez');
  assert.equal(fake.hits(OPEN, from).length, 0, 'çıkış kaçak borcunu değiştirmez');
  assert.ok(hits.length <= EVENTS * 5 / 2, `eski panel ${EVENTS * 5} istek atardı; şimdi ${hits.length}`);
  // Pencere dolunca ağır özetler yeniden gelir
  fake.push('VEHICLE_EXITED');
  assert.ok(await waitFor(() => fake.hits(/\/income-summary$/, from).length === 2, 12000), '30 sn sonra ciro yeniden çekilir');
  assert.ok(fake.hits(/\/income-summary$/, from)[1].at - fake.hits(/\/income-summary$/, from)[0].at >= 29500);
  await page.done();
});

test('başka bölüm açıkken olay veri istemez; genel bakış açılınca yalnız kirli bileşenler tazelenir', async () => {
  const page = await fake.open('#personel');
  const from = fake.log.length;
  for (let i = 0; i < 10; i++) fake.push('VEHICLE_EXITED');
  await sleep(2500);
  assert.deepEqual(names(fake.dataHits(from)), [], 'Personel açıkken BI isteği yok');
  const open = fake.log.length;
  await go(page, 'genel');
  await sleep(2000);
  assert.deepEqual(names(fake.dataHits(open)), ['bi/income-summary', 'bi/shifts', 'income-by-type/details', 'parking/spots']);
  await page.done();
});

test('kayıtlar açıkken olay yalnız kayıtları çeker; iptal listesi RECORD_CANCELLED ile ve yalnız burada', async () => {
  const page = await fake.open('#kayitlar');
  let from = fake.log.length;
  fake.push('VEHICLE_EXITED');
  await sleep(2000);
  assert.deepEqual(names(fake.dataHits(from)), ['bi/last-records']);
  await go(page, 'tarife');
  await sleep(1000);
  from = fake.log.length;
  fake.push('RECORD_CANCELLED');
  await sleep(2000);
  assert.deepEqual(names(fake.dataHits(from)), [], 'Tarife açıkken iptal olayı veri istemez');
  from = fake.log.length;
  await go(page, 'kayitlar');
  await sleep(5000);
  assert.deepEqual(names(fake.dataHits(from)), ['admin/fiscal-years', 'records/cancelled', 'bi/last-records'].filter((n) => n !== 'admin/fiscal-years').sort());
  await page.done();
});

// ---- Ölçüt 2 ----

test('geçmiş dönem seçiliyken canlı olay dönem kayıtlarını yeniden çekmez', async () => {
  const page = await fake.open('#kayitlar', { state: { years: [PAST] } });
  await selectPeriod(page, PAST.id);
  await sleep(1000);
  const from = fake.log.length;
  for (const type of ['VEHICLE_ENTERED', 'VEHICLE_EXITED', 'VEHICLE_RUNAWAY', 'RECORD_CANCELLED']) fake.push(type);
  await sleep(6000);
  assert.equal(fake.hits(HISTORY, from).length, 0);
  await go(page, 'kacaklar');
  await sleep(2000);
  assert.equal(fake.hits(HISTORY, from).length, 0, 'bölüm değişince de çekilmez');
  assert.ok(fake.hits(OPEN, from).length >= 1, 'açık borç döneme bağlı değil, sunucudan gelir');
  await page.done();
});

test('bugünü içeren dönem: yalnız Kayıtlar/Kaçaklar açıkken ve en çok 30 sn\'de bir', async () => {
  const year = current();
  const page = await fake.open('#kayitlar', { state: { years: [year] } });
  await selectPeriod(page, year.id);
  const selected = fake.hits(HISTORY).at(-1).at;
  await go(page, 'genel');
  await sleep(1000);
  let from = fake.log.length;
  fake.push('VEHICLE_EXITED');
  await sleep(3000);
  assert.equal(fake.hits(HISTORY, from).length, 0, 'genel bakışta dönem kayıtları çekilmez');
  from = fake.log.length;
  await go(page, 'kayitlar');
  for (let i = 0; i < 3; i++) { await sleep(3000); fake.push('VEHICLE_EXITED'); }
  await sleep(3000);
  assert.equal(fake.hits(HISTORY, from).length, 0, 'dönem seçiminden sonraki 30 sn içinde çekilmez');
  assert.ok(await waitFor(() => fake.hits(HISTORY, from).length === 1, 30000), 'süre dolunca bir kez');
  assert.ok(fake.hits(HISTORY, from)[0].at - selected >= 29500);
  fake.push('VEHICLE_EXITED');
  await sleep(3000);
  assert.equal(fake.hits(HISTORY, from).length, 1, 'hemen ardından gelen olay yeniden çekmez');
  await page.done();
});

// ---- Ölçüt 3 ----

test('uç varsa: borç toplamı ve Kaçaklar listesi sunucudan; son 100 kayıtta olmayan eski borç görünür', async () => {
  const old = record(5000, { licensePlate: '34ESK001', status: 'RUNAWAY', fee: 75 });
  const state = {
    records: Array.from({ length: 100 }, (_, i) => record(i + 1)),
    open: { totalDebt: 4375, totalElements: 61, content: [old] },
  };
  const page = await fake.open('', { state });
  assert.equal(await text(page, '#kpiDebt'), '₺4.375,00');
  assert.equal(await text(page, '#kpiDebtNote'), '61 araç · tüm kayıtlar');
  assert.deepEqual(fake.hits(OPEN).map((e) => e.search), ['?page=0&size=1'], 'genel bakış yalnız toplamı ister');
  const from = fake.log.length;
  await go(page, 'kacaklar');
  await sleep(1500);
  assert.deepEqual(fake.hits(OPEN, from).map((e) => e.search), ['?page=0&size=200']);
  assert.match(await text(page, '#runawayBody'), /34 ESK 001/);
  assert.equal(await text(page, '#rDebt'), '₺4.375,00');
  assert.equal(await page.$eval('#rPager', (e) => e.hidden), true);
  // Kaçak olayı listeyi ve toplamı tazeler
  fake.state.open = { totalDebt: 4400, totalElements: 62, content: [old] };
  fake.push('VEHICLE_RUNAWAY');
  assert.ok(await waitFor(async () => (await text(page, '#rDebt')) === '₺4.400,00', 8000));
  await page.done();
});

test('uç varsa: 200\'den çok açık kaçak sayfalanır', async () => {
  const content = Array.from({ length: 250 }, (_, i) => record(i + 1, { status: 'RUNAWAY' }));
  const page = await fake.open('#kacaklar', { state: { open: { totalDebt: 2500, totalElements: 250, content } } });
  assert.match(await text(page, '#rPagerInfo'), /250 açık kaçak · Sayfa 1 \/ 2/);
  assert.equal((await page.$$('#runawayBody tr')).length, 200);
  await page.click('#rNext');
  assert.ok(await waitFor(async () => /Sayfa 2 \/ 2/.test(await text(page, '#rPagerInfo')), 5000));
  assert.equal((await page.$$('#runawayBody tr')).length, 50);
  assert.equal(await text(page, '#rDebt'), '₺2.500,00', 'toplam sayfaya göre değişmez');
  await page.done();
});

test('uç yoksa (404): eski hesap sürer, son 100 kayıtla sınırlı olduğu yazar, uç yeniden yoklanmaz', async () => {
  const records = Array.from({ length: 100 }, (_, i) => record(i + 1));
  records[0] = record(1, { status: 'RUNAWAY', fee: 30 });
  const page = await fake.open('', { state: { records, open: null } });
  assert.equal(await text(page, '#kpiDebt'), '₺30,00');
  assert.equal(await text(page, '#kpiDebtNote'), '1 araç · yalnız son 100 kayıt');
  assert.match(await text(page, '#sec-genel .live-pill'), /Canlı/, '404 hata sayılmaz');
  assert.equal(fake.hits(HISTORY).length, 1, 'açılışta kayıtlar bir kez');
  const from = fake.log.length;
  records[1] = record(2, { status: 'RUNAWAY', fee: 20 });
  fake.push('VEHICLE_RUNAWAY');
  assert.ok(await waitFor(async () => (await text(page, '#kpiDebt')) === '₺50,00', 8000));
  assert.equal(fake.hits(HISTORY, from).length, 1);
  assert.equal(fake.hits(OPEN, from).length, 0);
  const entered = fake.log.length;
  fake.push('VEHICLE_ENTERED');
  await sleep(2500);
  assert.equal(fake.hits(HISTORY, entered).length, 0, 'giriş borç doğurmaz: genel bakış kayıtları çekmez');
  await go(page, 'kacaklar');
  await sleep(1500);
  assert.equal((await page.$$('#runawayBody tr')).length, 2);
  assert.equal(await text(page, '#rDebtNote'), '2 araç · yalnız son 100 kayıt');
  await page.done();
});

// ---- Ölçüt 4 ----

test('başarısız yenileme Canlı gösterilmez, artan aralıkla yeniden denenir, düzelince veri kendiliğinden gelir', async () => {
  const page = await fake.open('');
  const good = await page.evaluate('lastGoodTime.getTime()');
  fake.state.fail['/api/parking/spots'] = { status: 500 };
  const from = fake.log.length;
  fake.push('VEHICLE_ENTERED');
  assert.ok(await waitFor(async () => /Veri güncellenemedi/.test(await text(page, '#sec-genel .live-pill')), 8000));
  // Kalp atışı bağlantının canlı olduğunu söyler; verinin tazelendiğini değil
  fake.heartbeat();
  await sleep(500);
  assert.match(await text(page, '#sec-genel .live-pill'), /Veri güncellenemedi/);
  assert.equal(await page.evaluate('lastGoodTime.getTime()'), good, 'son başarılı zaman ilerlemez');
  assert.ok(await waitFor(() => fake.hits(/\/parking\/spots$/, from).length >= 4, 20000), 'yeniden denenir');
  const at = fake.hits(/\/parking\/spots$/, from).map((e) => e.at);
  const gaps = at.slice(1).map((t, i) => t - at[i]);
  assert.ok(gaps[0] >= 1800 && gaps[1] >= 3800 && gaps[2] >= 7800, 'aralıklar büyür: ' + gaps);
  fake.state.fail = {};
  fake.state.spots = [{ street: 'CUMHURIYET', licensePlate: '34TST001' }];
  assert.ok(await waitFor(async () => (await text(page, '#kpiSpots')) === '1', 20000));
  assert.match(await text(page, '#sec-genel .live-pill'), /Canlı/);
  assert.ok((await page.evaluate('lastGoodTime.getTime()')) > good);
  await page.done();
});

test('elle yenileme doğruyu söyler; açılışta yüklenemeyen bileşen de yeniden denenir', async () => {
  const page = await fake.open('', { state: { fail: { '/api/parking/bi/income-summary': { status: 500 } } } });
  assert.match(await text(page, '#sec-genel .live-pill'), /Veri güncellenemedi/);
  await page.click('#sec-genel .btn-refresh');
  assert.ok(await waitFor(async () => /tam yenilenemedi/.test(await text(page, '#toastStack'))));
  assert.doesNotMatch(await text(page, '#toastStack'), /Veriler yenilendi/);
  fake.state.fail = {};
  assert.ok(await waitFor(async () => (await text(page, '#kpiDaily')) === '₺100,00', 35000));
  await page.click('#sec-genel .btn-refresh');
  assert.ok(await waitFor(async () => /Veriler yenilendi/.test(await text(page, '#toastStack'))));
  await page.done();
});

test('gizli sekmede başarısız bileşen denenmez; görünür olunca denenir', async () => {
  const page = await fake.open('', { state: { fail: { '/api/parking/spots': { status: 500 } } } });
  await page.evaluate(() => window.__hide(true));
  await sleep(500);
  const from = fake.log.length;
  await sleep(10000);
  assert.equal(fake.dataHits(from).length, 0);
  await page.evaluate(() => window.__hide(false));
  assert.ok(await waitFor(() => fake.hits(/\/parking\/spots$/, from).length >= 1, 5000));
  await page.done();
});

test('yüklenemeyen veri "yok" ya da ₺0 diye gösterilmez', async () => {
  const fail = { status: 500 };
  const page = await fake.open('', { state: { open: null, fail: {
    '/api/parking/spots': fail, '/api/parking/bi/shifts': fail, '/api/parking/bi/last-records': fail,
    '/api/parking/bi/income-summary': fail,
  } } });
  for (const id of ['#kpiDaily', '#kpiSpots', '#kpiStaff']) assert.equal(await text(page, id), '—', id);
  assert.equal(await text(page, '#kpiDebt'), '—', 'eski sunucuda borç kayıtlar gelmeden yazılmaz');
  assert.equal(await text(page, '#zoneBars'), '');
  assert.equal(await text(page, '#miniShiftBody'), '');
  assert.equal(await text(page, '#recordsBody'), '');
  assert.match(await text(page, '#sec-genel .live-pill'), /Veri güncellenemedi/);
  fake.state.fail = {};
  assert.ok(await waitFor(async () => (await text(page, '#kpiDebt')) === '₺0,00', 35000), 'veri gelince borç yazılır');
  await page.done();
});

// ---- Ölçüt 5 ----

test('açılış: önce ve tek başına sürüm, sonra kalanı koşut', async () => {
  const page = await fake.open('', { state: { delay: { '/api/sync': 700, '/api/streets': 1500, '/api/admin/vehicle-types': 1500 } } });
  const sync = fake.hits(/^\/api\/sync$/)[0];
  const others = fake.log.filter((e) => e !== sync && e.path !== '/api/admin/notifications');
  assert.ok(sync.done > 0 && others.every((e) => e.at >= sync.done), 'sürüm yanıtından önce veri istenmez');
  const at = (p) => fake.hits(p)[0];
  assert.ok(at(/\/parking\/spots$/).at < at(/^\/api\/streets$/).done, 'veri cadde adlarını beklemez');
  assert.ok(at(/\/admin\/vehicle-types$/).at < at(/^\/api\/streets$/).done, 'adlar birbirini beklemez');
  assert.ok(at(/^\/api\/events$/).at >= at(/^\/api\/streets$/).done, 'akış yükleme bitince açılır');
  await page.done();
});

test('sonradan gelen cadde ve araç tipi adları çizime yansır', async () => {
  const state = {
    delay: { '/api/streets': 1000, '/api/admin/vehicle-types': 1000 },
    streets: [{ code: 'CUMHURIYET', displayName: 'Yeni Cadde Adı' }],
    vehicleTypes: [{ code: 'SMALL', displayName: 'Binek' }],
    spots: [{ street: 'CUMHURIYET' }],
    records: [record(1, { zone: null })],
  };
  const page = await fake.open('#kayitlar', { state });
  assert.match(await text(page, '#recordsBody'), /Yeni Cadde Adı Binek/);
  assert.match(await page.$eval('#kpiSpotsNote', (e) => e.textContent), /Yeni Cadde Adı 1/);
  await page.done();
});

test('401: giriş ekranına dönülür, sonrasında yeniden deneme yapılmaz', async () => {
  const page = await fake.open('', { ready: false, state: { fail: { '/api/parking/spots': { status: 401 } } } });
  await page.waitForSelector('#loginUsername', { visible: true });
  await sleep(500);
  const from = fake.log.length;
  await sleep(5000);
  assert.deepEqual(fake.log.slice(from).map((e) => e.path), []);
  assert.equal(await page.evaluate(() => localStorage.getItem('token')), null);
  assert.match(await text(page, '#loginErrorText'), /Oturumunuz sona erdi/);
  await page.done();
});

// ---- Kaçırılan olaylar ----

// Akıştan düşen olay: yalnız /api/sync?since= ile gelir; kalp atışı sürümün ilerlediğini söyler
function miss(type) {
  const event = { type, version: ++fake.version, payload: {} };
  fake.state.missed.push(event);
  return event;
}
function live(type) {
  fake.push(type);
  fake.state.missed.push({ type, version: fake.version, payload: {} });
}
const syncSince = (from) => fake.hits(/^\/api\/sync$/, from).filter((e) => e.search.includes('since='));

test('sync yoldayken akıştan gelen daha yeni olay aradaki olayı yutmaz', async () => {
  const page = await fake.open('');
  fake.state.delay['/api/sync'] = 1000;
  const from = fake.log.length;
  miss('VEHICLE_RUNAWAY');
  fake.heartbeat();
  assert.ok(await waitFor(() => syncSince(from).length >= 1, 5000));
  live('VEHICLE_ENTERED'); // sync yanıtından önce gelir
  assert.ok(await waitFor(() => fake.hits(OPEN, from).length >= 1, 8000), 'kaçan kaçak olayı borcu tazeler');
  assert.ok(await waitFor(async () => (await page.evaluate('live.version')) === fake.version && !(await page.evaluate('live.gap')), 8000), 'imleç yetişir');
  await page.done();
});

test('sync alınamazsa sonraki kalp atışında, gizli sekmede görününce aradaki olay yine alınır', async () => {
  const page = await fake.open('');
  fake.state.fail['/api/sync'] = { status: 500 };
  let from = fake.log.length;
  miss('VEHICLE_RUNAWAY');
  fake.heartbeat();
  assert.ok(await waitFor(() => syncSince(from).length >= 1, 5000));
  await sleep(300);
  live('VEHICLE_ENTERED');
  await sleep(300);
  fake.state.fail = {};
  fake.heartbeat();
  assert.ok(await waitFor(() => fake.hits(OPEN, from).length >= 1, 8000), 'başarısız sync sonrası');

  await sleep(5000);
  await page.evaluate(() => window.__hide(true));
  from = fake.log.length;
  miss('VEHICLE_RUNAWAY');
  fake.heartbeat();
  live('VEHICLE_ENTERED');
  await sleep(500);
  await page.evaluate(() => window.__hide(false));
  assert.ok(await waitFor(() => fake.hits(OPEN, from).length >= 1, 8000), 'gizli sekme sonrası');
  await page.done();
});

test('RESET\'ten önce başlamış sync yanıtı atılır', async () => {
  const page = await fake.open('');
  fake.state.delay['/api/sync'] = 1500;
  const from = fake.log.length;
  fake.version += 40;
  miss('VEHICLE_RUNAWAY');
  fake.heartbeat();
  assert.ok(await waitFor(() => syncSince(from).length >= 1, 5000));
  fake.version = 3; // sunucu sıfırlandı; yeni sürüm yanıtı eski sync yanıtından önce gelir
  fake.state.missed = [];
  delete fake.state.delay['/api/sync'];
  fake.streams.forEach((r) => r.write('event: RESET\ndata: {}\n\n'));
  await sleep(5000);
  assert.equal(await page.evaluate('live.version'), 3, 'eski yanıt imleci ileri atmaz');
  await page.done();
});

// ---- Kayıt sınırı ve Excel ----

test('son 100 kayıt: tablo ve düğme bunu söyler; daha azında not yok', async () => {
  const page = await fake.open('#kayitlar', { state: { records: Array.from({ length: 100 }, (_, i) => record(i + 1)) } });
  assert.match(await text(page, '#recordsNote'), /Yalnız son 100 kayıt gösteriliyor/);
  assert.equal(await text(page, '#btnExcel'), 'Excel (son 100 kayıt)');
  fake.state.records = [record(1)];
  fake.push('VEHICLE_EXITED');
  assert.ok(await waitFor(() => page.$eval('#recordsNote', (e) => e.hidden), 8000));
  await page.done();
});

test('Excel: dönem seçiliyse sunucu raporu; meşgulse (REPORT_BUSY) mesaj ve bekleme; 366 günden uzunsa istek yok', async () => {
  const page = await fake.open('#kayitlar', { state: { years: [PAST, LONG] } });
  await selectPeriod(page, PAST.id);
  assert.equal(await text(page, '#btnExcel'), 'Excel indir (dönem raporu)');
  let from = fake.log.length;
  await page.click('#btnExcel');
  assert.ok(await waitFor(async () => /kayitlar-test\.xlsx indirildi/.test(await text(page, '#toastStack'))));
  assert.deepEqual(fake.hits(/\/reports\/records$/, from).map((e) => e.search), ['?from=2025-01-01&to=2025-12-31&format=xlsx']);

  fake.state.fail['/api/admin/reports/records'] = {
    status: 503, headers: { 'Retry-After': '1' },
    body: { error: 'Şu anda başka bir rapor hazırlanıyor.', code: 'REPORT_BUSY' },
  };
  from = fake.log.length;
  await page.click('#btnExcel');
  assert.ok(await waitFor(async () => /başka bir rapor hazırlanıyor/.test(await text(page, '#toastStack'))));
  assert.equal(await page.$eval('#btnExcel', (b) => b.disabled), true, 'bekleme süresince kapalı');
  assert.ok(await waitFor(() => page.$eval('#btnExcel', (b) => !b.disabled), 8000));
  assert.equal(fake.hits(/\/reports\/records$/, from).length, 3, 'ilk istek + oturum katmanının iki 503 denemesi');
  assert.ok(!page.external.some((u) => u.includes('xlsx')), 'dönem raporunda Excel kütüphanesi inmez');

  await selectPeriod(page, LONG.id);
  from = fake.log.length;
  await page.click('#btnExcel');
  assert.ok(await waitFor(async () => /366 günden uzun/.test(await text(page, '#toastStack'))));
  assert.equal(fake.hits(/\/reports\//, from).length, 0);
  await page.done();
});

test('arşivleme: Excel indirilemezse dönem arşivlenmez', async () => {
  const page = await fake.open('#kayitlar', { state: { years: [PAST], fail: { '/api/admin/reports/records': { status: 500 } } } });
  await selectPeriod(page, PAST.id);
  await page.click('#btnArchive');
  await page.type('#confirmTyped', PAST.label);
  await page.click('#confirmOk');
  assert.ok(await waitFor(async () => /arşivlenmedi/.test(await text(page, '#toastStack'))));
  assert.equal(fake.hits(/\/archive$/).length, 0);
  fake.state.fail = {};
  await page.click('#btnArchive');
  await page.type('#confirmTyped', PAST.label);
  await page.click('#confirmOk');
  assert.ok(await waitFor(() => fake.hits(/\/archive$/).length === 1));
  await page.done();
});

// ---- CDN ----

test('CDN etiketleri sabit sürüm, integrity ve crossorigin taşır; Excel kütüphanesi açılışta inmez', async () => {
  const page = await fake.open('#kayitlar');
  const tags = await page.$$eval('script[src^="http"], link[rel="stylesheet"][href^="http"]', (els) => els.map((e) => ({
    url: e.src || e.href, integrity: e.integrity, cross: e.crossOrigin,
  })));
  // Google Fonts CSS'i tarayıcıya göre değiştiği için özet verilemez
  const pinned = tags.filter((t) => !t.url.startsWith('https://fonts.googleapis.com/'));
  assert.equal(pinned.length, 2);
  for (const t of pinned) assert.ok(/^sha384-/.test(t.integrity) && t.cross === 'anonymous', t.url);
  assert.ok(!page.external.some((u) => u.includes('xlsx')), 'açılışta xlsx istenmez');
  await page.done();
});

test('CDN erişilemezken panel açılır ve çalışır; Excel açıkça hata verir, yeniden denenebilir', async () => {
  const page = await fake.open('#kayitlar');
  assert.equal(await page.evaluate(() => typeof Chart), 'undefined');
  assert.equal((await page.$$('#recordsBody tr.clickable')).length, 1);
  for (let i = 1; i <= 2; i++) {
    await page.click('#btnExcel');
    assert.ok(await waitFor(async () => /Excel kütüphanesi indirilemedi/.test(await text(page, '#toastStack'))));
    assert.equal(page.external.filter((u) => u.includes('xlsx')).length, i);
  }
  assert.deepEqual(page.errors, []);
  await page.done();
});

test('gerçek CDN: özetler dosyalarla uyuşur, grafik ve Excel çalışır (ağ gerekir)', async () => {
  const page = await fake.open('', { cdn: true });
  await page.waitForFunction(() => typeof Chart !== 'undefined', { timeout: 30000 });
  assert.ok(await waitFor(() => page.evaluate('!!incomeChart'), 10000), 'grafik çizilir');
  assert.match(await page.$eval('#sec-genel .btn-refresh i', (e) => getComputedStyle(e, '::before').content), /^".+"$/, 'ikon stili uygulandı');
  await go(page, 'kayitlar');
  await page.click('#btnExcel');
  assert.ok(await waitFor(async () => /Excel dosyası indirildi/.test(await text(page, '#toastStack')), 40000));
  await page.done();
});

// ---- Kaçış ----

test('sunucudan gelen değerler innerHTML\'e kaçırılarak yazılır', async () => {
  const bad = '<img src=x onerror="window.__xss=1">';
  const row = record(1, {
    licensePlate: bad, vehicleType: bad, street: bad, zone: { zoneName: bad }, collectedByUsername: bad,
    deviceId: bad, paymentMethod: bad, status: 'RUNAWAY', foreignPlate: true, foreignCountryCode: bad, cancelReason: bad,
  });
  const state = {
    records: [row], open: { totalDebt: 1, totalElements: 1, content: [row] },
    shifts: [{ username: bad, zoneName: bad, revenue: 1, activeMinutes: 1 }], spots: [{ street: bad, zoneName: bad }],
    cancelled: [{ plate: bad, zoneName: bad, previousStatus: bad, cancelledBy: bad, cancelReason: bad }],
    tariffs: [{ id: bad, status: bad, note: bad, createdByUsername: bad, paidStart: bad, paidEnd: bad }],
    vehicleTypes: [{ code: 'X', displayName: bad }], streets: [{ code: bad, displayName: bad }],
    years: [{ id: 9, label: bad, startDate: bad, endDate: bad }],
  };
  const page = await fake.open('', { state });
  for (const sec of ['kayitlar', 'kacaklar', 'tarife', 'genel']) { await go(page, sec); await sleep(500); }
  await go(page, 'kayitlar');
  await page.click('#recordsBody tr.clickable');
  await sleep(500);
  assert.equal(await page.evaluate(() => window.__xss), undefined);
  assert.equal((await page.$$('#dashboardRoot img')).length, 0);
  await page.done();
});

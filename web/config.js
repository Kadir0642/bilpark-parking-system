// Global Configuration for Web Apps
// API adresi sayfanin acildigi yere gore secilir:
//  - Yayindaki sayfa (asagidakiler disindaki tum hostlar) -> her zaman uretim (Render) backend'i.
//  - Yerel gelistirme (file://, localhost, 127.0.0.1, [::1], yerel ag IPv4'u), oncelik sirasiyla:
//     1) window.BILPARK_API_BASE (config.js'den ONCE tanimlanirsa), ornek:
//          <script>window.BILPARK_API_BASE = 'http://localhost:8080';</script>
//     2) Adres cubugunda ?api=... (IDE'den 8080'de calisan backend icin: admin-panel.html?api=http://localhost:8080)
//     3) Varsayilan: ayni bilgisayardaki demo backend (docker compose, 8081 portu)
//    1 ve 2 yalnizca localhost ya da yerel ag IPv4 adresi kabul eder; digerleri yok sayilir.
// Baska bir uretim backend'i icin PRODUCTION_API_BASE degistirilir.
// Testler: web/test/config.test.mjs
const PRODUCTION_API_BASE = 'https://bilpark-api-rtdl.onrender.com';

// Yerel ag IPv4'u: 10/8, 172.16/12, 192.168/16 (dort sayisal bolumun tamami aranir)
function isPrivateIPv4(host) {
    const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(host);
    if (!m) return false;
    const [a, b, c, d] = m.slice(1).map(Number);
    if ([a, b, c, d].some(n => n > 255)) return false;
    return a === 10 || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168);
}

function isLocalHost(host) {
    return host === 'localhost' || host === '127.0.0.1' || host === '[::1]' || isPrivateIPv4(host);
}

// Gecerli bir yerel API adresini sondaki / isaretleri olmadan dondurur; degilse null
function localApiBase(value) {
    if (typeof value !== 'string' || !/^https?:\/\//i.test(value)) return null;
    let url;
    try { url = new URL(value); } catch (e) { return null; }
    if (!isLocalHost(url.hostname) || url.username || url.password || url.search || url.hash) return null;
    return (url.origin + url.pathname).replace(/\/+$/, '');
}

// Saf fonksiyon: page = { protocol, hostname, search } (window.location), preset = window.BILPARK_API_BASE
function resolveApiBase(page, preset) {
    const isFile = page.protocol === 'file:';
    if (!isFile && !isLocalHost(page.hostname)) return PRODUCTION_API_BASE;
    return localApiBase(preset)
        || localApiBase(new URLSearchParams(page.search).get('api'))
        || 'http://' + (!isFile && isPrivateIPv4(page.hostname) ? page.hostname : 'localhost') + ':8081';
}

const CONFIG = {
    BASE_URL: resolveApiBase(window.location, window.BILPARK_API_BASE)
};

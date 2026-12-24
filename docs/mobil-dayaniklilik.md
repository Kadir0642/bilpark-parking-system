# Mobil uygulama: onaylanan işlem kaybolmaz

Görevlinin telefonda onayladığı giriş, ödeme ve kaçak işlemi hiçbir yolda sessizce kaybolmaz. Bu belge kuralları ve koddaki yerlerini anlatır.

## Telefonda tutulan listeler

| Anahtar | İçerik | Kod |
|---|---|---|
| `pending_check_ins_v1` | Gönderilmeyi bekleyen girişler. Biçimi 1.0.1+10 ile aynıdır, **değiştirilmez** | `core/entry_queue.dart` |
| `unsent_check_ins_v1` | Sunucunun kesin reddettiği girişler | `core/unsent_entries.dart` |
| `exit_journal_v1` | Ödeme ve kaçak işlemleri | `core/exit_journal.dart` |
| `local_trace_v1` | Görevlinin sildiği kayıtların izi (son 100) | `core/local_trace.dart` |
| `error_log_v1` | Son 20 uygulama hatası; plaka, token ve hata metni yazılmaz | `core/error_log.dart` |

Hepsi `core/durable_store.dart` üzerinden yazılır. Yazma hatası yutulmaz (üstteki bantta görünür, dakikada bir yeniden denenir). Okunamayan içerik `<anahtar>_bozuk` altına yedeklenir.

## Giriş

- Çevrimiçi giriş de önce diske yazılır, sonra gönderilir. Aynı `checkInRequestId` kullanıldığı için tekrar gönderim çift kayıt açmaz.
- **Geçici** (kuyrukta kalır): ağ hatası, zaman aşımı, 408, 423, 429, 5xx ve `409 CONFLICT`.
- **Kesin** (listeye geçer): diğer 4xx ve `409 ALREADY_PARKED`. Kayıt önce listeye yazılır, sonra kuyruktan çıkar.
- 503 dışındaki 5xx'i üç kez alan kayıt kuyruğun arkasına geçer; arkasındakileri ve yeni girişleri bekletmez.
- 23 saat 50 dakikadan eski kayıt kendiliğinden gönderilmez, görevliye sorulur: sunucu 24 saatten eski istemci saatini kabul etmez, isteğin geldiği anı yazar.

## Ödeme ve kaçak

- İşlem, 5 saniyelik geri alma süresi başlamadan günlüğe yazılır; yalnızca kesin sonuçla kapanır.
- Uygulama ölürse ya da yanıt gelmezse (ağ, zaman aşımı, 408, 5xx) işlem "sonucu belirsiz" olur. Uygulama sunucuya yalnızca **sorar** (`/parking/fee-preview`, sonra `/parking/history/search`).
- İşlem **asla kendiliğinden yeniden gönderilmez**. Görevli "Ödemeyi kaydet" dediğinde önce aracın aynı kalışta (giriş saati) içeride olduğu doğrulanır; sunucunun tutarı değişmişse sorulur.
- Çıkış uç noktasına istek kimliği eklendiğinde değişecek tek yer `ExitIntent.toQuery` işlevidir; kimlik zaten `ExitIntent.id` alanında saklanır.

## Oturum kapanışı

Sıra `core/session.dart` dosyasındadır: bekleyen işlemler gönderilir ve sonucu beklenir (en çok 20 sn), vardiya sunucuda kapatılır, token en son silinir. Gönderilemeyen kaldıysa görevliye söylenir ve karar ona bırakılır.

## Ağ

- Sıradan istekler tek kalıcı istemciyi paylaşır (`ApiClient.httpClient`); canlı akış (SSE) kendi istemcisini kullanır. Boşta kalma süresi varsayılandır (15 sn).
- Yazma istekleri asla kendiliğinden tekrarlanmaz. Bayat bağlantıya denk gelen GET bir kez yeni bağlantıyla denenir.
- Liste tazelemeleri üst üste binmez. Canlı olay kaynaklı okuma 503 alınca hemen yinelenmez, 8-16 sn sonra (ya da `Retry-After` kadar) bir kez daha denenir.

## Yedekleme (`allowBackup=false`)

Üzerine güncelleme etkilenmez: veriler uygulamanın kendi klasöründe kalır, cihaz kimliği ve kuyruk korunur. Kapatılan yalnızca bulut yedeğidir; açık kalsaydı yedekten kurulan ikinci bir telefon aynı cihaz kimliğini ve bekleyen işlemleri devralabilirdi. Android 12 ve üstünde telefondan telefona aktarımı ayrıca `dataExtractionRules` yönetir; o kural henüz eklenmedi.

## Testler

`entry_durability_test`, `exit_journal_test`, `shift_end_test`, `http_client_test`, `error_log_test`. Süreç ölümü, bellekteki nesneler atılıp aynı disk içeriğiyle yenileri kurularak taklit edilir.

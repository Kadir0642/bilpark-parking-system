# BilPark API: sunucu özetleri, sınırlı okumalar ve hata sözleşmesi

Bu belge para toplamlarını sunucudan okuyan uçları ve hata yanıtlarının anlamını tanımlar. Hepsi **ekleme**dir: var olan alan, uç ve iş kodu değişmedi. Eski APK (1.0.1+10) ve eski panel yeni sunucuyla çalışmaya devam eder.

Yeni istemci eski sunucuyla konuşabilir. Yeni uçlar orada `404 NOT_FOUND` döner; istemci eski hesabına düşmeli ve rakamın eksik olabileceğini göstermelidir.

Genel kurallar `docs/api-asama5.md` ile aynıdır: `Authorization: Bearer <jwt>`, hata gövdesi `{"error","code"}`, tarih-saat Europe/Istanbul yerel saati (dilim eki yok), para TL cinsinden `number` (iki haneye yuvarlanmış).

## 1. `GET /api/me/summary` (OFFICER, ADMIN)

Giriş yapmış kullanıcının **bugün** kapattığı kayıtların toplamı. Parametre almaz. Bütün kayıtlardan SQL ile hesaplanır, liste sınırı yoktur.

```json
{
  "date": "2026-12-23",
  "asOf": "2026-12-23T18:40:12",
  "username": "ayse.k",
  "cash": 1250.0,
  "pos": 400.0,
  "collected": 1650.0,
  "paidCount": 42,
  "subscriptionExits": 3,
  "runawayCount": 1,
  "runawayAmount": 75.0
}
```

| Alan | Anlamı |
|---|---|
| `date` | Özetin günü (Europe/Istanbul) |
| `asOf` | Hesabın yapıldığı an |
| `cash` | **Teslim edilecek nakit**: `PAID` + `CASH` ücretleri |
| `pos` | `PAID` + `POS` ücretleri |
| `collected` | Bütün `PAID` ücretleri |
| `paidCount` | `PAID` kayıt sayısı (abonelik çıkışları dahil) |
| `subscriptionExits` | `PAID` + `SUBSCRIPTION` sayısı |
| `runawayCount`, `runawayAmount` | Bu kullanıcının bugün bildirdiği `RUNAWAY` sayısı ve borcu (tahsilata girmez) |

- Ölçüt: kaydı **kapatan kullanıcı** ve **çıkış saati** `[bugün 00:00, yarın 00:00)`. Cihaz, saha ve giriş saati bakılmaz: gün içinde sahası değişen görevlinin önceki sahadaki nakdi de sayılır.
- `CANCELLED` kayıt hiçbir alana girmez. İptal sonrası rakam düşer.
- Kayıt yoksa bütün rakamlar `0`'dır, hiçbir alan `null` olmaz. `DEVELOPER` rolü `403` alır.

## 2. `GET /api/admin/runaways/open?page=0&size=50` (ADMIN)

Açık kaçak borcu: `status = RUNAWAY` ve `debtPaid = false`. Toplam ve adet **bütün kayıtlardan** gelir, liste sayfalıdır.

```json
{
  "totalDebt": 4375.0,
  "content": [
    {
      "id": 981, "licensePlate": "34ABC123", "street": "TEVFIK_BEY",
      "zone": { "id": 1, "zoneName": "Tevfik Bey - Bölüm 1" },
      "entryTime": "2026-12-23T09:10:00", "exitTime": "2026-12-23T11:42:00",
      "vehicleType": "SMALL", "fee": 55.0, "status": "RUNAWAY", "debtPaid": false,
      "collectedByUsername": "ayse.k", "foreignPlate": false, "foreignCountryCode": null
    }
  ],
  "page": 0,
  "size": 50,
  "totalElements": 61,
  "totalPages": 2
}
```

- `totalDebt` ve `totalElements` (açık kaçak adedi) her sayfada aynıdır; kart bunlardan beslenmelidir, `content` toplanmamalıdır.
- `content` öğeleri `GET /api/parking/bi/last-records` öğeleriyle **aynı nesnedir** (örnekte alanların bir bölümü gösterildi).
- Sıra: en yeni çıkış önce. `size` varsayılan 50, 1-200 arasına çekilir; negatif `page` 0 sayılır. Sondan sonraki sayfada `content` boştur, toplamlar yine doludur.

## 3. Geçmiş listeleri

| İstek | Sonuç |
|---|---|
| `GET /api/parking/history?street=TEVFIK_BEY` | Değişmedi: caddenin giriş saatine göre son 50 kaydı |
| `GET /api/parking/history?street=TEVFIK_BEY&status=RUNAWAY` | Yeni, isteğe bağlı süzgeç: caddenin yalnız kaçak kayıtları, en yeni **200**; aynı nesneler ve aynı sıra. `RUNAWAY` dışındaki her değer `400 BAD_REQUEST` |
| `GET /api/parking/history/search?plate=34AB` | En yeni **200** eşleşme. Boşluk ve tire atıldıktan sonra 2 karakterden kısa sorgu "kayıt yok" yanıtını alır: `404 NOT_FOUND` (kayıt bulunmayan aramayla aynı) |
| `GET /api/parking/bi/last-records?start&end` | Değişmedi, sınır yok |

Eski sunucu `status` parametresini tanımaz ve karışık son 50 kaydı döndürür. İstemci gelen listeyi `status` alanına göre yine süzmelidir.

## 4. Lisans durumunda sürüm bilgisi

`GET /api/license/status` yanıtına iki isteğe bağlı alan eklenebilir:

```json
{ "state": "ACTIVE", "minBuild": 10, "latestBuild": 12 }
```

- Sunucuda `APP_MIN_BUILD` ve `APP_LATEST_BUILD` ortam değişkenlerinden gelir. Değişken yoksa ya da pozitif tam sayı değilse alan yanıtta **hiç bulunmaz**. Varsayılan budur.
- Sunucu hiçbir isteği bu alanlara göre reddetmez. Değer, uygulama sürümündeki `+` sonrası sayıdır (`1.0.1+10` için 10).

## 5. Hata sözleşmesi

| Durum | HTTP | `code` | İstemci ne yapar |
|---|---|---|---|
| İş kuralı reddi (`ALREADY_PARKED`, `INVALID_PLATE`...) | 4xx | kendi kodu | Tekrar denemez, mesajı gösterir |
| Bozuk istek (tarih, sayı, eksik parametre, bozuk `%` kodlaması) | 400 | `BAD_REQUEST` / `VALIDATION_ERROR` | Tekrar denemez |
| İstek gövdesi üst sınırı 256 KB | 413 | `PAYLOAD_TOO_LARGE` | Tekrar denemez |
| Geçici kilit, kilitlenme (deadlock) ya da sıralama çakışması | **503** + `Retry-After` | `SERVICE_UNAVAILABLE` | İşlem **yapılmadı**; bekleyip aynı isteği yineler (eskiden `409 CONFLICT`) |
| Veritabanına ulaşılamıyor, geçerli tarife yüklenemiyor | 503 + `Retry-After` | `SERVICE_UNAVAILABLE` | Bekleyip yineler |
| Beklenmeyen sunucu hatası | **500** | `INTERNAL_ERROR` | Girişi kuyrukta tutar (eskiden `400 BAD_REQUEST` ve ham iç mesaj) |

500 gövdesi iç mesaj taşımaz. `error` metni genel bir Türkçe cümledir (veritabanı hatasında "Veritabanı hatası oluştu. Lütfen tekrar deneyin."); istemci metne değil koda bakmalıdır:

```json
{ "error": "Beklenmeyen bir hata oluştu. Lütfen tekrar deneyin.", "code": "INTERNAL_ERROR" }
```

Benzersizlik çakışması (aynı kayıt zaten var) `409 CONFLICT` olarak kalır.

Hata gövdesi, istek başka bir tür istese de (`Accept: text/event-stream`) JSON'dur ve hata kendi durum koduyla gelir. Eskiden canlı akıştaki bir sunucu hatası istemciye `401` olarak görünebiliyordu; `401` artık yalnız gerçekten geçersiz oturum demektir.

500'ler sunucu günlüğüne ve geliştiricinin hata listesine yazılır: aynı hata sınıfı ve uç için dakikada en çok bir kez, plakalar maskelenerek.

## 6. `GET /api/health`

```json
{ "status": "UP", "time": "2026-12-23T15:40:12Z", "lastDb": "OK", "lastDbAt": "2026-12-23T15:39:58Z", "recent5xx": 0 }
```

- `status` her zaman `UP`, HTTP her zaman 200'dür ve uç veritabanına dokunmaz: izleyici yalnız sürecin ayakta olduğunu ölçer.
- `lastDb`: son veritabanı işleminin sonucu, `OK` ya da `FAILED`; `lastDbAt` onun zamanı. Açılıştan beri işlem olmadıysa ikisi de bulunmaz. Eski bir `OK` "şu an çalışıyor" demek değildir.
- `recent5xx`: son 5 dakikada 5xx dönen yanıt sayısı (503 dahil).

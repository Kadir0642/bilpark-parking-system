# Canlı senkron sözleşmesi

Araç listesinin olaylarla güncel tutulması: olay türleri, sıra garantisi, liste sürümü (`X-Sync-Version`), eksik
tamamlama ve istemcinin izleyeceği kesin adımlar. Yeni mobil uygulama ve panel yalnız bu belgeye bakarak yazılabilir.
[api-asama3.md](api-asama3.md) §5'teki bağlanma, bilet ve kare biçimi aynen geçerlidir; burada yalnız eklenenler ve
kesinleşen garantiler vardır. **Hiçbir alan silinmedi ya da yeniden adlandırılmadı.**

"Eski sunucu" bu belgeden önceki sürümü, "yeni sunucu" bu belgeyi uygulayan sürümü anlatır.

## 1. Garantiler

| # | Garanti |
|---|---|
| G1 | `version` commit sırasını izler. N sürümünü gören biri için N'den küçük yeni bir olay sonradan **ortaya çıkmaz**. |
| G2 | Bir akışta olaylar artan `version` sırasıyla gelir. Yeniden bağlanınca `since` sonrası önce oynatılır, sonra canlı olaylar sürer; arada boşluk olmaz. |
| G3 | Olay, iş verisiyle aynı veritabanı işlemindedir: veri varsa olay da vardır, işlem geri alındıysa ikisi de yoktur. |
| G4 | `X-Sync-Version: V` ile gelen araç listesi, V'ye kadarki (V dahil) bütün olayları yansıtır. |
| G5 | Araç satırının kimliği (`spotId` = satırın `id` değeri) yeniden kullanılmaz. Aynı plaka yeniden girerse yeni kimlik alır. |

`version` değerleri artar ama **ardışık değildir** (geri alınan işlemler, görünmeyen olaylar). Sayı atlaması kayıp
demek değildir.

## 2. Olaylar

Zarf: `{version, type, scope, zoneId, street, targetUserId?, at, payload}`. Akışta (`GET /api/events`) ve
`GET /api/sync?since=` yanıtında aynıdır. **Kalın** alanlar yenidir; eski sunucuda ve deploy'dan önce yazılmış
olaylarda (7 gün saklanır) bulunmaz.

| `type` | `scope` | `payload` |
|---|---|---|
| `VEHICLE_ENTERED` | `ZONE` | `plate, vehicleType, zoneId, street, side, entryTime, hasSubscription, foreignPlate, foreignCountryCode, spotId,` **`accumulatedDebt`**`,` **`spot`** |
| `VEHICLE_EXITED` | `ZONE` | `plate, recordId, zoneId, street, fee, paymentMethod, exitTime,` **`spotId`** |
| `VEHICLE_RUNAWAY` | `ZONE` | `plate, recordId, zoneId, street, debt, exitTime,` **`spotId`** |
| `VEHICLE_CANCELLED` | `ZONE` | `plate, recordId, zoneId, street,` **`spotId`** (yanlış giriş iptali, araç listeden çıkar) |
| `RECORD_CANCELLED` | `ZONE` | `recordId, plate, previousStatus, fee` (kapanmış kayıt iptali, listeden araç çıkarmaz) |
| `TARIFF_UPDATED` | `GLOBAL` | `GET /api/tariff/current` yanıtının aynısı |
| `VEHICLE_TYPES_UPDATED` | `GLOBAL` | `{vehicleTypes: [...]}` |
| `LICENSE_UPDATED` | `GLOBAL` | `{expiresOn, graceDays, state}` |
| `USER_UPDATED` | `USER` | `{userId, username, zoneId, role,` **`street`**`}`. Açık akış bu olaydan sonra yeni bölümün olaylarını gönderir; istemci bölümü değiştiyse 5.5'teki RESET adımlarını uygular (`C` hariç) ya da yeniden giriş ister. |
| `USER_DEACTIVATED` | `USER` | `{userId, username}` |
| `NOTIFICATION_CREATED` | `USER` | `{id, type, title}` (yalnız ADMIN görür) |

- `spot`, `GET /api/parking/filter` yanıtındaki **satırın aynısıdır** (aynı alan adları, aynı biçim, `id` ve `zone`
  nesnesi dahil). Yeni istemci satırı buradan alır, düz alanlardan kurmaz. Düz alanlar eski istemciler içindir.
- `spotId`, giriş olayında eklenen, diğer üçünde **silinecek satırın `id` değeridir**. `recordId` kapanan kaydın
  kimliğidir; ikisi farklı tablolardır, karıştırılmaz.

```json
{"version":812,"type":"VEHICLE_ENTERED","scope":"ZONE","zoneId":1,"street":"TEVFIK_BEY","at":"2026-12-24T10:15:00.120",
 "payload":{"plate":"34ABC123","vehicleType":"SMALL","zoneId":1,"street":"TEVFIK_BEY","side":"LEFT",
  "entryTime":"2026-12-24T10:15:00.118","hasSubscription":false,"foreignPlate":false,"foreignCountryCode":null,
  "spotId":5521,"accumulatedDebt":70.0,
  "spot":{"id":5521,"version":0,"currentPlate":"34ABC123","street":"TEVFIK_BEY",
   "zone":{"id":1,"street":"TEVFIK_BEY","zoneNumber":1,"zoneName":"Tevfik Bey - Bölüm 1","leftLandmark":"...","rightLandmark":"..."},
   "region":"Merkez","neighborhood":"Bilecik","side":"LEFT","entryTime":"2026-12-24T10:15:00.118",
   "currentType":"SMALL","status":"ACTIVE","foreignPlate":false,"foreignCountryCode":null,
   "accumulatedDebt":70.0,"hasSubscription":false}}}
```

`spot.version` satırın iç kilit sayacıdır, olay sürümü **değildir**; kullanılmaz.

Görünürlük: ADMIN her şeyi; memur `GLOBAL`, kendi `USER` ve kendi bölümünün `ZONE` olaylarını görür (bölümsüz eski
araçlarda cadde eşleşir).

## 3. Kontrol kareleri

| Kare | Veri | Anlamı |
|---|---|---|
| `HELLO` | `{version, userId, role, zoneId}` | İlk kare. `version` genel son sürümdür; `since` ile bağlanan istemci bunu imleç yapmaz. |
| `HEARTBEAT` | `{version, at}` | 25 sn'de bir. `version` **bu istemcinin görebildiği** ve bu bağlantıdan gönderilmiş son sürümdür. Başka bölgenin olayı artık büyütmez. |
| `RESET` | `{version}` | `since`'ten devam edilemiyor (7 günden eski, 500'den fazla eksik olay ya da veritabanı değişmiş). |

- `HEARTBEAT.version > C` ise gerçekten kaçan bir olay vardır: `GET /api/sync?since=C`. Eski sunucuda bu değer
  geneldir, boş yanıt gelebilir; istemci bu çağrıyı 90 sn'de birden sık yapmaz. `HEARTBEAT.version < C` normaldir.
- 60 sn hiç kare gelmezse bağlantı ölü sayılır.
- Sunucu akışı şu durumlarda kapatır: 30 dk doldu; kullanıcı pasife alındı (önce `USER_DEACTIVATED` gelir) ya da
  şifresi sıfırlandı; istemci çok geride kaldı (1000 bekleyen kare); sunucu kapanıyor. Hepsinde yapılacak aynıdır:
  beklemeyle `since=C` ile yeniden bağlan. Olay kaybolmaz.

## 4. Liste sürümü: `X-Sync-Version`

`GET /api/parking/filter?street=` ve `GET /api/parking/spots` yanıtlarında bulunur (gövde değişmedi, boş listede de
vardır). Tarayıcıdan okunabilir (CORS `Access-Control-Expose-Headers`).

- Satırlar ve V aynı andan gelir. `accumulatedDebt` ve `hasSubscription` V'den biraz **daha yeni** olabilir.
- V yalnız **bu araç listesi** için geçerlidir. Tarife, lisans, kullanıcı gibi diğer veriler hakkında bir şey
  söylemez. Bu yüzden **akış imleci V'ye taşınmaz**.
- Satır sırası garanti değildir; istemci kendisi sıralar.

## 5. İstemcinin izleyeceği algoritma

### Durum

| Ad | Anlamı |
|---|---|
| `C` | Akış imleci: işlenen son olay sürümü. `since` olarak gönderilir. |
| `rows` | `id → satır` |
| `V` | `rows`'un dayandığı son listenin `X-Sync-Version` değeri |
| `removed` | Çıktığı bilinen `spotId` kümesi (G5 sayesinde kalıcı doğrudur; yalnız RESET'te boşaltılır) |
| `buffer` | Bir liste isteği uçuştayken gelen araç olayları; istek yokken boştur |
| `held` | Bir `/sync?since=` isteği uçuştayken akıştan gelen olaylar; istek yokken boştur |
| `epoch` | Her başlangıçta ve her RESET'te 1 artar. Her istek, gönderildiği andaki değeri yanına alır. |

### 5.1 Başlangıç

1. `GET /api/sync` (`since` yok) → `C = version`.
2. Ekran verileri yüklenir; araç listesi 5.3 ile alınır.
3. `GET /api/events?since=C` açılır. 2 ile paralel olabilir ama 1 bitmeden başlamaz.

### 5.2 Olay gelince

Akış olayları `onStreamEvent`'ten girer; `/sync` yanıtındakiler doğrudan `onEvent`'e verilir (5.5).

```
onStreamEvent(e):
  if /sync?since= uçuşta: held.add(e)  # C ilerlemez, yoksa yanıttaki daha eski olay atılırdı
  else onEvent(e)

onEvent(e):
  if e.version <= C: return          # yinelenen
  C = e.version
  if e araç olayı değil: ilgili işleyiciye ver; return
  if liste isteği uçuşta: buffer.add(e)
  applyVehicle(e)

applyVehicle(e):
  switch e.type
    VEHICLE_ENTERED:
      if payload.spot yok: listeyi yeniden iste (5.6); return
      if e.version <= V: return                  # liste zaten yansıtıyor
      upsert(payload.spot)
    VEHICLE_EXITED, VEHICLE_RUNAWAY, VEHICLE_CANCELLED:
      if payload.spotId var: remove(spotId)      # V'ye bakılmaz, her zaman güvenlidir
      else if e.version > V: currentPlate == payload.plate olan satırı sil   # eski olay

upsert(spot):
  if spot.id in removed: return                  # geç gelen yanıt çıkmış aracı diriltmesin
  if aynı currentPlate'e sahip, id'si DAHA BÜYÜK satır var: return   # plaka yeniden girmiş, gelen satır eski
  aynı currentPlate'e sahip, id'si daha küçük satırı (ve geçici yerel satırı) sil
  rows[spot.id] = spot

remove(id):
  removed.add(id); rows.delete(id)
```

`spotId` varken **plakaya göre silinmez**: plaka yeniden girmiş olabilir.

### 5.3 Liste (anlık görüntü) alma

```
fetchList():
  aynı anda tek istek; uçuşta istek varsa yenisini başlatma, bitince bir kez daha al
  buffer = []                                    # istekten ÖNCE
  yanıt = GET /api/parking/filter?street=...
  istek eski epoch'tan: yanıtı at
  hata: buffer = []; eski rows durur ve olaylarla güncellenmeye devam eder; beklemeyle yeniden dene
  başlık yok ya da sayı değil: eski sunucu, 5.6
  V = başlık
  rows = yanıttaki satırlar (removed içindekiler hariç; memur kendi bölümünü süzer)
  buffer'daki olayları sırayla applyVehicle ile uygula; buffer = []
```

Uçuştaki istek sırasında olaylar hem eldeki listeye hem `buffer`'a yazılır: ekran beklemez, yanıt da olayı silmez.
`C` bu adımda **değişmez**.

### 5.4 Kendi işlemi

- Giriş yanıtı (`POST /api/parking/check-in`) tam satırdır: `upsert(yanıt)`. Kendi `VEHICLE_ENTERED` olayı sonra
  gelince aynı `id` üstüne yazılır, çift satır olmaz. Liste istenmez.
- **İstisna:** istek eski `epoch`'ta gönderildiyse (yanıt beklenirken RESET geldiyse) yanıt satır olarak **eklenmez**;
  birleştirilmiş tek `fetchList()` istenir. RESET aradaki olayları atlar: araç bu sırada çıkmış olabilir ve çıkış
  olayı artık gelmez. İşlemin başarılı olduğu kullanıcıya yine gösterilir.
- Çıkış, kaçak ve iptal başarılı olunca elindeki satırın `id` değeriyle `remove(id)`. Liste istenmez.
- Yanıt alınamadıysa (zaman aşımı) sonuç belirsizdir; akış doğrusunu getirir, liste istenmez.

### 5.5 Kopma, eksik tamamlama ve RESET

- Yeniden bağlanma `GET /api/events?since=C` ile **tek başına yeterlidir**; öncesinde `/sync` gerekmez.
- `GET /api/sync?since=C` (HEARTBEAT ileri olduğunda), aynı anda tek istek:
  1. Uçuştayken akış olayları `held`'de bekler, HEARTBEAT yok sayılır.
  2. Yanıt: `events` sırayla `onEvent`'e verilir. `hasMore: true` ise yeni `C` ile yinelenir, `held` beklemeye devam
     eder. `hasMore: false` ise `C = max(C, version)`, sonra `held` sırayla `onEvent`'e verilir ve boşaltılır.
  3. Hata ya da zaman aşımı: `held` **uygulanmadan atılır**, akış kapatılıp `since=C` ile yeniden açılır. (Uygulansaydı
     `C` eksik olayın önüne geçerdi.)
  4. İstek eski `epoch`'tansa yanıt atılır.
- `RESET` karesi ya da `resetRequired: true`: `epoch += 1`, `C = version` (**küçülebilir**), `removed = {}`,
  `held = []`, `buffer = []`, `V = 0`; sonra bütün ekran verisi yeniden yüklenir ve `fetchList()` çağrılır. RESET
  `/sync` uçuştayken de hemen uygulanır.

HEARTBEAT ne zaman ileri olur: yeni sunucuda G2 nedeniyle akış içinde olay atlanmaz, `HEARTBEAT.version` da aynı
bağlantıdan daha önce gönderilen son olaydır. Bu yüzden durum yalnız istemci bir kareyi kendisi düşürdüyse (ör.
çözülemeyen JSON) ya da akışı `since` vermeden açtıysa oluşur. Eski sunucuda ise olağandır. Adımlar ikisinde de aynıdır.

### 5.6 Eski sunucuya düşüş

| Belirti | Davranış |
|---|---|
| Listede `X-Sync-Version` yok | `V = 0`; `buffer`'daki bütün olaylar yanıta uygulanır. Bugünkü yenileme davranışı (girişten sonra birleştirilmiş tek liste okuması) sürer. |
| `VEHICLE_ENTERED` içinde `spot` yok | Olay deploy'dan önce yazılmıştır ya da sunucu eskidir: birleştirilmiş tek `fetchList()`. |
| `spot` var, `accumulatedDebt` null | Satırı ekle, birleştirilmiş tek `fetchList()`. |
| Silen olayda `spotId` yok | 5.2'deki plaka yolu |

Karar oturum başında bir kez verilmez, **her yanıt ve her olay için** ayrı verilir: sunucu oturum sürerken
yenilenebilir ya da geri alınabilir.

### 5.7 Seyrek uzlaştırma (sigorta)

Bazı değişikliklerin olayı yoktur ya da başka bölgeye gider: araç içerideyken açılan ya da biten abonelik
(`hasSubscription`) ve başka bölgedeki kaçak kaydının iptali (`accumulatedDebt`). Bunun için:

- Liste ekranda görünürken son başarılı liste 10 dakikadan eskiyse `fetchList()`. Ekran görünmüyorsa istek yok; öne
  gelince aynı kural uygulanır.
- `RECORD_CANCELLED`, `previousStatus = RUNAWAY` ve plaka `rows` içindeyse birleştirilmiş tek `fetchList()`.
- Tahsil edilecek tutar her zaman sunucudan gelir (`fee-preview`, çıkış yanıtı); listedeki borç bilgilendirmedir.

## 6. Uyumluluk

| | Eski sunucu | Yeni sunucu |
|---|---|---|
| **Eski uygulama / panel** | bugünkü | Değişiklik gerekmez. `version <= C` olanı atma kuralı artık olay kaybettirmez; başka bölge için boş `/sync` çağrıları biter. |
| **Yeni istemci** | 5.6 | Bu belge |

## 7. Sunucu tarafı (özet)

- Olaylar işlem boyunca bellekte birikir. Commit'ten hemen önce JPA yazımları gönderilir, ardından tek gidiş-dönüşte
  `pg_advisory_xact_lock` alınıp satırlar eklenir. Kilit işlemin istediği son kilittir (kilitlenme döngüsüne giremez)
  ve commit ile bırakılır. Böylece numara sırası commit sırasıdır. `sync_events`'e yazan her kod bu yoldan geçmelidir.
- Commit'ten sonra yazan istek yalnız tek dağıtıcıyı uyandırır. Dağıtıcı `id > son` satırları okur ve istemci
  kuyruklarına koyar; soket yazımı ayrı iş parçacıklarındadır. Yavaş telefon yalnız kendini geciktirir.
- Boşta zamanlayıcılı veritabanı okuması yoktur. Bağlı istemci yoksa commit sonrası okuma da yapılmaz.
- Birden çok örnekte numara sırası yine doğrudur (kilit veritabanındadır). Ancak başka örneğin olayı bu örneğin
  istemcilerine ancak bu örnekteki sonraki yazımda ya da yeniden bağlanınca ulaşır; bkz.
  [olcekleme-plani.md](olcekleme-plani.md) §3.

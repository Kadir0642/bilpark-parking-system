# Mobil uygulama: tek araç listesi ve oturumun sürmesi

Telefondaki araç listesinin tek sahibi vardır; canlı olaylar listeyi istek atmadan günceller. Uygulama kapanıp açılınca görevli aynı gün içinde, internet olmasa da kaldığı yerden sürer. Sunucuyla konuşma kuralları [api-canli-senkron.md](api-canli-senkron.md) belgesindedir; burada telefondaki karşılığı anlatılır.

## Parçalar

| Dosya | Görevi |
|---|---|
| `core/sync_event.dart` | Olay zarfı ve akış imleci (`C`). İmlecin tek kopyası vardır, taşıma ve depo paylaşır |
| `core/spot_store.dart` | Saf depo: satırlar, `V`, çıkanlar, bekleyen olaylar. Ağ, zamanlayıcı ve arayüz içermez |
| `core/street_feed.dart` | Listeyi ne zaman isteyeceğine karar verir, yineler, telefona yazdırır. `GET /parking/filter` yalnızca buradan çağrılır |
| `core/live_sync.dart` | Canlı akış: bağlanma, `since` ile sürme, duraklatma |
| `core/session_store.dart` | Oturum kaydı ve son liste |
| `core/shift_summary.dart` | Vardiya özeti: sunucu toplamı ya da eski hesap |

Ana sayfa ve Cadde ekranı yalnızca depoyu dinler. Değişmeyen satır aynı nesne kalır; yeni giren araç yalnızca kendi kartını çizdirir.

## Liste ne zaman istenir

- Oturum başında (`/sync` yanıtından **sonra**) ve RESET'te.
- Olay tek başına yetmediğinde: eski sunucu, `spot` taşımayan olay, bilinmeyen borç, iptal edilen kaçak kaydı.
- Liste ekrandayken son okuma 10 dakikadan eskiyse.
- Sunucu bir işlemi reddettiğinde (ör. "araç zaten içeride") ya da görevli listeyi aşağı çektiğinde.

Başkasının girişi ve çıkışı, kendi girişimiz ve çıkışımız, sekme değiştirme ve yeniden bağlanma liste **istemez**. Karar her yanıt ve her olay için ayrı verilir; sunucu oturum sürerken yenilenebilir ya da geri alınabilir.

Sözleşmeye ek iki istemci kuralı: RESET'ten önce gönderilmiş girişin yanıtı satır olarak eklenmez, liste sorulur. `/sync` yanıtı beklenirken akıştan gelen olaylar bekletilir, yanıttan sonra sırayla uygulanır.

## Oturumun sürmesi

Açılışta şu koşulların hepsi sağlanırsa şifre sorulmaz: token var, süresi dolmamış, kayıttaki kullanıcıya ait ve oturum bugün (Türkiye saatiyle) açılmış. `/me` arkada sorulur; rol ya da saha değiştiyse var olan yeniden giriş akışı çalışır.

Oturumu yalnızca şunlar bitirir: teyitli 401, çıkış, pasife alma, gün dönümü ve "Ben değilim". Ağ hatası ve 503 bitirmez. Uygulama açıkken gün dönerse görevli yarım işte bırakılmaz; ana ekrandayken ve bağlantı varken biter.

## Ortak telefon

Sürdürülen oturumda bütün sekmelerin üstünde kullanıcının adı, "Ben değilim" ve "Evet, benim" düğmeleri durur. "Ben değilim" önceki görevlinin vardiyasını sunucuda kapatmaz.

Bekleyen giriş, ödeme ve reddedilen giriş onu yapan görevlinindir (`AppConstants.isMine`). Başka görevlinin oturumunda gönderilmez, sunucuya sorulmaz, silinmez, üstteki bantta sayılmaz ve aynı araca işlem yapmayı engellemez.

## Telefonda ne saklanır

| Anahtar | İçerik | Ne zaman silinir |
|---|---|---|
| `session_v1` | Kullanıcı adı, rol, saha, gün | Oturum bitince |
| `last_list_v1` | İçerideki araçlar: kimlik, plaka, taraf, tip, giriş saati, abonelik, yabancı plaka bilgisi | Oturum bitince |
| `last_catalog_v1` | Tarife ve araç tipleri (kişisel veri yok) | Oturum bitince |

Plaka kişisel veridir: borç ve bölge ayrıntısı yazılmaz, liste başka kullanıcı, saha ya da gün için okunmaz. Uygulama gün sonunda kapalıysa silme bir sonraki açılışta yapılır. Silme tek yerdedir: `ApiClient.clearToken`.

## Arka plan

Uygulama 60 saniye arka planda kalınca canlı akış ve ekran zamanlayıcıları durur. Öne gelince akış kaldığı sürümden (`since`) sürer, liste yeniden yüklenmez. 60 saniye, kısa çıkışlar (fotoğraf, arama) bağlantıyı koparmasın diye seçildi; aynı süre sessiz bağlantının ölü sayıldığı süredir.

## Testler

`spot_store_test` (kurallar), `spot_store_random_test` (rastgele yarışlar; kırmızıda tohumu yazar), `street_feed_test`, `live_events_load_test`, `request_count_test` (bir saatlik istek tablosu), `session_store_test`, `session_restore_test`, `ownership_test`, `shift_summary_test`.

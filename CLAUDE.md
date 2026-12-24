# BilPark: proje talimatı

Bu dosya, repoda çalışan her yapay zeka agent'ının tek kaynağıdır (Claude Code okur; diğer agent'lar için bkz. AGENTS.md). Yöntem (orkestrasyon) agent'ın skill'indedir; bu dosya yalnızca BilPark'a özgü bilgiyi taşır. Kısa tutulur.

**Durum (24 Aralık 2026):** canlıda; main `7a7f38d`; Flyway canlıda (28 Kasım'dan beri) ve main'de V11. Telefonlardaki saha uygulaması: 1.0.1+10.

## 1. Ürün ve parçalar
Açık hava otopark takip sistemi (plaka girişi/çıkışı, tarife, tahsilat, vardiya, abonelik, borç sorgusu).
- `backend/`: Spring Boot 4, Java 21, Flyway, PostgreSQL. API sözleşmeleri `docs/api-*.md`, canlı belge `/swagger-ui.html`.
- `mobile/`: Flutter saha uygulaması (Android; plaka kamera okuması ML Kit). Flutter 3.50.1 (CI'da sabit).
- `web/`: statik yönetim paneli ve vatandaş QR borç sayfası (düz HTML/CSS/JS, GitHub Pages). `web-admin/` erken prototip, kullanılmıyor.
- Canlı: Render Free (Docker, `main`'den elle deploy) + Neon Free (Postgres). `/api/health` izlenir.
- Belge dizini: `docs/README.md`. Genel bakış: `README.md`.

## 2. Komutlar
- Backend test: `cd backend && ./mvnw -B test` (Docker varsa Testcontainers testleri de koşar, yoksa atlanır; atlananı "geçti" sayma).
- Saat dilimi: `TurkeyTimeZoneExtension` her test sınıfından önce JVM'i Europe/Istanbul yapar (üretimle aynı); makine UTC olsa bile testler İstanbul'da koşar. Gerçek UTC koşusu için eklentiyi kapat: `./mvnw -B test -DargLine="-Duser.timezone=UTC -Djunit.jupiter.extensions.autodetection.enabled=false"`. Toplam test sayısını ayrıca raporla ("çıkış 0" yetmez).
- Flutter: `cd mobile && flutter pub get && flutter analyze && flutter test`. CI ikisini de koşar; `integration_test/` cihaz ister, CI'da yoktur.
- İmzalı release APK: `BILPARK_KEY_PROPERTIES` ortam değişkeni anahtar özellik dosyasını gösterir, ardından `flutter build apk --release`. Ayrıntı `docs/android-imzalama.md`. Anahtar ve özellik dosyası ASLA commit'lenmez, çıktıda/raporda yazılmaz. Telefona kurarken eski uygulamanın ÜZERİNE güncelle (silip kurma yeni cihaz kimliği üretir).
- Web paneli yerelde: `python -m http.server 5500 -d web`, sonra `admin-panel.html?api=http://localhost:8080`. Tam yığın: `docs/yerel-demo.md`.
- CI: `maven.yml` (`mvn -B package`, JDK 21), `flutter.yml` (analyze + test) ve `web.yml` (web testleri; yalnız `web/` değişince koşar). Koşanların hepsi yeşil olmadan birleştirme istenmez.

## 3. Çalışma kuralları
- Orkestrasyon skill'i kullanılır: orkestratör planlar, alt agent'lar iş yapar.
- Her agent kendi worktree'sinde ve kendi dalında (`claude/<konu>`) çalışır; başkasının dalına/dosyasına dokunmaz, dosya sahipliği brief'te yazılıdır.
- PR'ı yalnızca kullanıcı birleştirir. Agent'lar asla birleştirmez, `main`'e doğrudan push etmez.
- Agent'lar PR'ı **taslak (draft)** açar: `gh pr create --draft`. Taslak GitHub'da birleştirilemez. Bağımsız inceleme geçince, düzeltmeler uygulanıp son commit'te CI yeşil olunca orkestratör `gh pr ready <no>` ile hazıra çevirir ve kullanıcıya bildirir. Kullanıcı yalnızca hazır işaretli PR'ları birleştirir.
- Her PR'ı yazandan FARKLI bir model inceler; düzeltmeler yazara geri gider.
- PR açmadan önce yazar kendi diff'ini (`git diff origin/main...HEAD`) satır satır öz inceler ve raporda "öz inceleme: N düzeltme" yazar. Öz inceleme bağımsız incelemenin yerini tutmaz.
- Claude Code'un yerleşik `/ship`, `/steward` ve `/code-review` komutlarını yalnızca kullanıcı bir oturumda yazarak başlatır; hiçbiri birleştirmez, farklı model incelemesinin yerini tutmaz. `/code-review ultra` ücretlidir, kullanıcının maliyet onayı gerekir.
- Erken birleştirilmiş bir PR'ın düzeltmesi, güncel `main`'den açılan yeni dalda ve yeni PR'da yapılır.
- Push'tan önce `git fetch origin` ve `origin/main`'i dala birleştir. Commit'ler sık atılır.
- Commit mesajı Türkçe; sonuna imza satırı: `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>` (kullanılan modele göre ad değişir). PR gövdesi `🤖 Generated with [Claude Code](https://claude.com/claude-code)` ile biter.
- Sahadaki uygulama sözleşmesi `backend/src/test/java/com/bilpark/backend/contract/` altındadır (1.0.1+10). Test düşerse sunucu değişikliği düzeltilir; beklentiler (alan, tür, değer, durum, hata kodu) YALNIZCA o sürümün desteği bilerek bırakıldığında (kullanıcı kararı) değiştirilir. İstisna: beklentiler değişmez, hazırlık kodu (veri kurma, arıza üretme) sunucunun iç yapısı değişince uyarlanabilir.
- Şema değişikliği yeni Flyway migration'ıdır; uygulanmış olan asla düzenlenmez. Davranış değişikliğine test eklenir.
- Ücretli hiçbir şey (hesap, plan, satın alma) kullanıcı onayı olmadan kullanılmaz.
- Kabuk komutlarında ters tırnak kullanma. Sahte sırlar `test-secret-…` önekiyle başlar.
- Raporlar Türkçe ve kısa; test sayıları açık yazılır.

## 4. Korunan kaynaklar (agent'lar dokunmaz)
- Canlı Render servisi, Neon veritabanı ve UptimeRobot: bağlanma, deploy etme, ayar değiştirme yok. Deploy'u yalnızca kullanıcı yapar.
- Kullanıcının yerel demo konteynerleri (başlatma, durdurma, silme, veritabanına yazma yok) ve başka projelerin konteynerleri. Test için kendi geçici Testcontainers'ın serbesttir; ayrı proje adı ve boş portlar kullan, bitince `down -v`.
- Kullanıcının kişisel telefonu: agent'lar brief açıkça izin vermedikçe telefonda adb KULLANMAZ. İzin varsa bile yalnızca kurulum, `adb reverse`, `logcat`, salt okunur `dumpsys` ve `flutter test integration_test`; `adb shell input`, `monkey` ve `am start` hiçbir koşulda yok.
- Ana checkout (repo kök klasörü): kullanıcının commit'lenmemiş değişiklikleri olabilir. Orada çalışma; worktree kullan.
- Çalışan başka bir agent'ın ya da demonun kullandığı worktree silinmez.

## 5. Deploy prosedürü (kullanıcı yapar)
1. Neon'da yedek dal aç (ör. `yedek-v<N>-<tarih>`).
2. Render'da Manual Deploy (Auto-Deploy kapalı, `main`'den).
3. Deploy log'unda Flyway satırını gör: "Successfully applied N migration(s) ... vXX".
4. `/api/health` UP olmalı.
5. Geliştirici sayfasında "Flyway sürümü" beklenen numarayı göstermeli.

İlk geçiş ayrıntıları: `docs/1-kasim-canliya-gecis.md`. Mobil değişiklikler APK ile gider, deploy gerektirmez.

## 6. Numara kaydı
- Main'de uygulanmış son Flyway migration: V11 (yabancı plaka ülke kodu). Canlıda uygulanmış: V11 (28 Kasım 2026, main `b738a73`).
- Sıradaki boş numara: V12. Numaralar brief'te önceden dağıtılır; kullanılmazsa sıradaki iş alır.
- Yeni migration eklenince bu bölüm ve Durum satırı aynı PR'da güncellenir.

## 7. Herkese açıklık kuralları
Repo herkese açıktır; lisans "Tüm hakları saklı" (`LICENSE`). Şunlar repoya, PR'a, commit mesajına ve raporlara YAZILMAZ:
- müşteri/firma adı, sözleşme, fiyat ve pazarlık bilgisi;
- gerçek sır, parola, anahtar, kişisel veri, gerçek plaka;
- yerel kullanıcı yolları, makine adları;
- kapanmamış güvenlik zayıflığının ayrıntısı (kullanıcıya özel bildirilir).

Demo verisi kurgusaldır.

## 8. Yerel bilgiler
Yerel dosya yolları, not klasörü, imza anahtarının yeri ve çalışan agent'ların durumu bu repoda YOKTUR. Orkestratörün kalıcı hafızasında ve kullanıcının yerel not klasöründe tutulur; agent bunları orkestratörün brief'inden alır.

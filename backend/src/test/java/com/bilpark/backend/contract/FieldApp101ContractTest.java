package com.bilpark.backend.contract;

import com.bilpark.backend.license.LicenseService;
import com.bilpark.backend.model.LicenseInfo;
import com.bilpark.backend.model.ParkingRecord;
import com.bilpark.backend.model.ParkingStatus;
import com.bilpark.backend.model.Role;
import com.bilpark.backend.model.StreetLocation;
import com.bilpark.backend.model.Tariff;
import com.bilpark.backend.model.User;
import com.bilpark.backend.repository.LicenseInfoRepository;
import com.bilpark.backend.repository.ParkingRecordRepository;
import com.bilpark.backend.repository.TariffRepository;
import com.bilpark.backend.repository.UserRepository;
import com.bilpark.backend.repository.ZoneRepository;
import com.bilpark.backend.service.TariffService;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.webmvc.test.autoconfigure.AutoConfigureMockMvc;
import org.springframework.boot.webmvc.test.autoconfigure.MockMvcPrint;
import org.springframework.context.annotation.Import;
import org.springframework.http.MediaType;
import org.springframework.mock.web.MockHttpServletResponse;
import org.springframework.scheduling.config.IntervalTask;
import org.springframework.scheduling.config.ScheduledTask;
import org.springframework.scheduling.config.ScheduledTaskHolder;
import org.springframework.security.crypto.password.PasswordEncoder;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

import java.nio.charset.StandardCharsets;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.time.LocalDate;
import java.time.LocalDateTime;
import java.time.ZoneOffset;
import java.time.format.DateTimeFormatter;
import java.time.temporal.ChronoUnit;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import java.util.stream.Stream;

import static com.bilpark.backend.contract.JsonShape.assertShape;
import static org.junit.jupiter.api.Assertions.*;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.*;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.request;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/**
 * SAHADAKİ UYGULAMA SÖZLEŞMESİ: saha uygulaması 1.0.1+10 (commit 6312f18).
 *
 * <p>Telefonlardaki APK geç güncellenir; sunucu onun okuduğu her alanı, türü, HTTP durumunu ve hata
 * {@code code} değerini korumalıdır. Liste sunucunun bugünkü yanıtından değil, uygulamanın kodundan
 * çıkarılmıştır (her bölümde dosya adı yazılı; {@code git show 6312f18:mobile/lib/<dosya>}).
 *
 * <p>Beklentiler (alan, tür, değer, HTTP durumu, hata kodu) YALNIZCA bu sürümün desteği bilerek bırakıldığında
 * değiştirilir (CLAUDE.md §3); test düşüyorsa düzeltilecek olan sunucu değişikliğidir. Sunucunun iç yapısı
 * değişirse hazırlık kodu (veri kurma, arıza üretme) uyarlanabilir. Alan eklemek serbesttir.
 */
@SpringBootTest(properties = {
        // Ayrı bellek veritabanı: tarife ve lisans burada değiştiriliyor, diğer test bağlamları etkilenmesin
        "spring.datasource.url=jdbc:h2:mem:bilpark_contract;DB_CLOSE_DELAY=-1;INIT=SET TIME ZONE 'Europe/Istanbul'",
        "bilpark.rate-limit.login.max-failures=3",
        "bilpark.rate-limit.login.per-ip=15"})
// yanıt dökümü kapalı: başlıkları, akışa yazan parçacıkla aynı anda gezerdi (bkz. SynchronizedResponses)
@AutoConfigureMockMvc(print = MockMvcPrint.NONE)
@ActiveProfiles("test")
@Import({FaultyDataSource.class, SynchronizedResponses.class})
class FieldApp101ContractTest {

    @Autowired MockMvc mvc;
    @Autowired JsonMapper mapper;
    @Autowired Clock clock;
    @Autowired UserRepository users;
    @Autowired ZoneRepository zones;
    @Autowired ParkingRecordRepository records;
    @Autowired TariffRepository tariffs;
    @Autowired TariffService tariffService;
    @Autowired LicenseInfoRepository licenses;
    @Autowired LicenseService licenseService;
    @Autowired List<ScheduledTaskHolder> schedulers;
    @Autowired PasswordEncoder passwordEncoder;

    private static final String STREET = "TEVFIK_BEY";
    private static final Map<String, String> TOKENS = new ConcurrentHashMap<>();

    /** core/live_sync.dart: 60 sn kare gelmezse bağlantı ölü sayılır (heartbeatTimeout). */
    private static final Duration MAX_HEARTBEAT_INTERVAL = Duration.ofSeconds(45);

    /** Kare istekten biraz sonra gelebilir (gönderim ayrı iş parçacığında olabilir); okuma bu kadar bekler. */
    private static final Duration FRAME_WAIT = Duration.ofSeconds(10);

    @AfterEach
    void healDatabase() {
        FaultyDataSource.heal();
    }

    // ---- tarife gövdesi (core/tariff.dart: Tariff.fromJson, core/vehicle_types.dart) -----------------------

    private static final String[] TARIFF = {
            "id:num", "status:str", "effectiveFrom:time?",
            "small.firstHour:num", "small.extraHour:num", "large.firstHour:num", "large.extraHour:num",
            "freeMinutes:num", "paidStart:hhmm", "paidEnd:hhmm",
            "subscription.small:num", "subscription.large:num", "upcoming:obj?",
            "vehicleTypes[].code:str", "vehicleTypes[].displayName:str", "vehicleTypes[].iconKey:str",
            "vehicleTypes[].sortOrder:num", "vehicleTypes[].enabled:bool", "vehicleTypes[].firstHour:num?",
            "vehicleTypes[].extraHour:num?", "vehicleTypes[].subscriptionMonthly:num?"};

    private static final String[] VEHICLE_TYPES = {
            "[].code:str", "[].displayName:str", "[].iconKey:str", "[].sortOrder:num"};

    // =======================================================================================================
    // Giriş ve kendi hesabım: screens/auth_screen.dart, main.dart (_onUserUpdated)
    // =======================================================================================================

    @Test
    void login_and_me() throws Exception {
        JsonNode officer = ok(app(loginRequest("tevfik", "test-officer-pass"), null));
        // token/username/role doğrudan atanır; assignedZone'dan street, id (int? parametresi), zoneName okunur
        assertShape("POST /auth/login (görevli)", officer, "token:str", "username:str", "role:str",
                "assignedZone.id:int", "assignedZone.street:str", "assignedZone.zoneName:str");
        assertEquals("OFFICER", officer.get("role").asString());
        assertEquals("tevfik", officer.get("username").asString());
        assertEquals(STREET, officer.get("assignedZone").get("street").asString());

        JsonNode admin = ok(app(loginRequest("admin", "test-admin-pass"), null));
        assertShape("POST /auth/login (yönetici)", admin, "token:str", "username:str", "role:str", "assignedZone:obj?");
        assertTrue(admin.get("assignedZone").isNull(), "yöneticide saha yok: uygulama saha seçim ekranını açar");

        assertShape("GET /me", ok(app(get("/api/me"), officer())), "role:str", "zoneId:num", "zoneName:str");
        assertShape("GET /me (yönetici)", ok(app(get("/api/me"), admin())), "role:str", "zoneId:num?", "zoneName:str?");
    }

    // core/api_client.dart (parseError, 429 dalı), core/login_feedback.dart
    @Test
    void login_refusals() throws Exception {
        String ip = "203.0.113.10";
        JsonNode first = refused(app(loginRequest("yok-biri", "test-secret-yanlis"), null)
                .header("X-Forwarded-For", ip), 401, "UNAUTHORIZED");
        assertShape("401 giriş", first, "remainingAttempts:int");
        refused(app(loginRequest("yok-biri", "test-secret-yanlis"), null).header("X-Forwarded-For", ip),
                401, "UNAUTHORIZED");

        MockHttpServletResponse locked = send(app(loginRequest("yok-biri", "test-secret-yanlis"), null)
                .header("X-Forwarded-For", ip));
        JsonNode body = assertRefused(locked, 429, "LOGIN_LOCKED");
        assertShape("429 LOGIN_LOCKED", body, "retryAfterSeconds:int");
        assertRetryAfter(locked);

        // IP sınırı: farklı kullanıcı adları, aynı adres
        String spray = "203.0.113.11";
        MockHttpServletResponse last = null;
        for (int i = 0; i < 16; i++) {
            last = send(app(loginRequest("sprey" + i, "x"), null).header("X-Forwarded-For", spray));
        }
        assertShape("429 RATE_LIMITED", assertRefused(last, 429, "RATE_LIMITED"), "retryAfterSeconds:int");
        assertRetryAfter(last);
    }

    // screens/change_password_screen.dart, screens/settings_screen.dart (vardiya bitirme)
    @Test
    void change_password_and_logout() throws Exception {
        newOfficer("sozlesme-parola", 2L);
        String token = login("sozlesme-parola", "test-secret-sozlesme-1");

        refused(app(passwordChange("test-secret-yanlis", "test-secret-yeni-parola-7"), token),
                400, "PASSWORD_MISMATCH");
        refused(app(passwordChange("test-secret-sozlesme-1", "kisa"), token), 400, "WEAK_PASSWORD");

        JsonNode changed = ok(app(passwordChange("test-secret-sozlesme-1", "test-secret-yeni-parola-7"), token));
        assertShape("POST /me/password", changed, "token:str");
        String fresh = changed.get("token").asString();
        ok(app(get("/api/me"), fresh));
        ok(app(post("/api/auth/logout"), fresh));
    }

    // core/api_client.dart: 401 oturumu kapatır, 403 sunucu mesajını gösterir
    @Test
    void unauthorized_and_forbidden() throws Exception {
        refused(app(get("/api/me"), "gecersiz"), 401, "UNAUTHORIZED");
        refused(app(get("/api/parking/filter").param("street", STREET), null), 401, "UNAUTHORIZED");
        refused(app(get("/api/sync"), "gecersiz"), 401, "UNAUTHORIZED");
        refused(app(get("/api/events"), "gecersiz"), 401, "UNAUTHORIZED");
        // görevli başka bölümde işlem yapamaz
        refused(app(checkIn(plate(), UUID.randomUUID().toString()).param("zoneId", "2"), officer()), 403, "FORBIDDEN");
    }

    // =======================================================================================================
    // Herkese açık listeler (token'sız): core/streets.dart, core/vehicle_types.dart, core/tariff.dart,
    // screens/dashboard_screen.dart (tarife kartı)
    // =======================================================================================================

    @Test
    void public_lists() throws Exception {
        JsonNode streets = ok(app(get("/api/streets"), null));
        assertShape("GET /streets", streets, "[].id:num", "[].code:str", "[].displayName:str", "[].sortOrder:num",
                "[].zones[].id:num", "[].zones[].zoneNumber:num", "[].zones[].zoneName:str",
                "[].zones[].leftLandmark:str", "[].zones[].rightLandmark:str");
        List<String> codes = strings(streets, "code");
        assertTrue(codes.contains(STREET), codes.toString());
        // uygulama /streets'ten aldığı kodu olduğu gibi geri gönderir
        for (String code : codes) {
            ok(app(get("/api/parking/filter").param("street", code), admin()));
            ok(app(get("/api/parking/history").param("street", code), admin()));
        }

        JsonNode types = ok(app(get("/api/vehicle-types"), null));
        assertShape("GET /vehicle-types", types, VEHICLE_TYPES);
        assertTrue(strings(types, "code").containsAll(List.of("SMALL", "LARGE")), types.toString());
        assertTrue(strings(types, "iconKey").containsAll(List.of("car", "truck")), types.toString());

        JsonNode tariff = ok(app(get("/api/tariff/current"), null));
        assertShape("GET /tariff/current", tariff, TARIFF);
        assertEnabledPrices("GET /tariff/current", tariff);
    }

    // =======================================================================================================
    // Araç girişi, liste, ücret önizlemesi: core/entry_queue.dart (sorgu parametreleri),
    // screens/parking_map_screen.dart, screens/dashboard_screen.dart, screens/vehicle_detail_screen.dart
    // =======================================================================================================

    @Test
    void check_in_list_and_fee_preview() throws Exception {
        String plate = foreignPlate();
        oldRunawayDebt(plate, 40.0);
        Instant enteredAt = Instant.now().minus(30, ChronoUnit.MINUTES).truncatedTo(ChronoUnit.SECONDS);
        String requestId = UUID.randomUUID().toString();

        // PendingEntry.toQuery ile birebir aynı parametre adları. Sunucu tanımadığı parametreyi sessizce yok
        // sayar; bu yüzden her birinin etkisi aşağıda listeden okunarak doğrulanır.
        MockHttpServletRequestBuilder entry = post("/api/parking/check-in")
                .param("plate", plate).param("street", STREET).param("type", "LARGE").param("side", "RIGHT")
                .param("zoneId", "1").param("checkInRequestId", requestId)
                .param("foreignPlate", "true").param("foreignCountryCode", "D")
                .param("clientEntryTime", DateTimeFormatter.ofPattern("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'")
                        .withZone(ZoneOffset.UTC).format(enteredAt));
        JsonNode created = ok(app(entry, officer()));
        assertShape("POST /parking/check-in", created, "accumulatedDebt:num");
        assertEquals(40.0, created.get("accumulatedDebt").asDouble());
        ok(app(entry, officer())); // kuyruk aynı isteği yeniden gönderir: yine 2xx

        JsonNode row = row(ok(app(get("/api/parking/filter").param("street", STREET), officer())),
                "currentPlate", plate);
        assertShape("GET /parking/filter", row, "currentPlate:str", "currentType:str", "entryTime:time", "side:str",
                "hasSubscription:bool", "accumulatedDebt:num", "zone.id:num", "foreignPlate:bool",
                "foreignCountryCode:str");
        assertEquals("LARGE", row.get("currentType").asString());
        assertEquals("RIGHT", row.get("side").asString());
        assertEquals(1, row.get("zone").get("id").asInt());
        assertTrue(row.get("foreignPlate").asBoolean());
        assertEquals("D", row.get("foreignCountryCode").asString());
        assertFalse(row.get("hasSubscription").asBoolean());
        assertEquals(40.0, row.get("accumulatedDebt").asDouble());
        assertEquals(LocalDateTime.ofInstant(enteredAt, clock.getZone()),
                LocalDateTime.parse(row.get("entryTime").asString()), "clientEntryTime işlenmeli");

        String subscriber = subscriberPlate();
        ok(app(checkIn(subscriber, UUID.randomUUID().toString()), officer()));
        JsonNode sub = row(ok(app(get("/api/parking/filter").param("street", STREET), officer())),
                "currentPlate", subscriber);
        assertShape("GET /parking/filter (abone)", sub, "hasSubscription:bool", "side:str",
                "foreignCountryCode:str?");
        assertTrue(sub.get("hasSubscription").asBoolean());
        assertEquals("LEFT", sub.get("side").asString());

        JsonNode preview = ok(app(get("/api/parking/fee-preview").param("plate", plate), officer()));
        assertShape("GET /parking/fee-preview", preview, "durationMinutes:num", "paidMinutes:num", "freeMinutes:num",
                "fee:num", "hasSubscription:bool", "segments[].date:date", "segments[].start:time",
                "segments[].end:time", "segments[].paid:bool", "segments[].minutes:num");
        refused(app(get("/api/parking/fee-preview").param("plate", plate()), officer()), 404, "VEHICLE_NOT_FOUND");
    }

    // screens/parking_map_screen.dart (checkInVehicle hata dalları), core/entry_queue.dart (409 ayrımı)
    @Test
    void check_in_refusals() throws Exception {
        String plate = plate();
        String requestId = UUID.randomUUID().toString();
        ok(app(checkIn(plate, requestId), officer()));

        refused(app(checkIn(plate, UUID.randomUUID().toString()), officer()), 409, "ALREADY_PARKED");
        refused(app(checkIn("!", UUID.randomUUID().toString()), officer()), 400, "INVALID_PLATE");
        refused(app(checkIn(plate(), UUID.randomUUID().toString()).param("type", "BUS"), officer()),
                400, "UNKNOWN_VEHICLE_TYPE");
        refused(app(checkIn(plate(), UUID.randomUUID().toString()).param("type", "MOTORCYCLE"), officer()),
                400, "VEHICLE_TYPE_INACTIVE");

        // çıkışı yapılmış aracın girişi kuyruktan yeniden gelirse uygulama bunu "gönderildi" sayar
        ok(app(post("/api/parking/check-out").param("plate", plate).param("paymentMethod", "CASH"), officer()));
        refused(app(checkIn(plate, requestId), officer()), 409, "DUPLICATE_REQUEST");
    }

    // =======================================================================================================
    // Çıkış, kaçak, iptal: screens/parking_map_screen.dart (_execute), screens/vehicle_detail_screen.dart,
    // widgets/cancel_entry_dialog.dart
    // =======================================================================================================

    @Test
    void check_out() throws Exception {
        String plate = plate();
        ok(app(checkIn(plate, UUID.randomUUID().toString()), officer()));

        refused(app(post("/api/parking/check-out").param("plate", plate).param("paymentMethod", "SUBSCRIPTION"),
                officer()), 400, "NO_SUBSCRIPTION");
        JsonNode paid = ok(app(post("/api/parking/check-out").param("plate", plate).param("paymentMethod", "POS"),
                officer()));
        assertShape("POST /parking/check-out", paid, "fee:num", "paymentMethod:str");
        assertEquals("POS", paid.get("paymentMethod").asString());

        refused(app(post("/api/parking/check-out").param("plate", plate), officer()), 409, "ALREADY_PROCESSED");
        refused(app(post("/api/parking/check-out").param("plate", plate()), officer()), 404, "VEHICLE_NOT_FOUND");

        String subscriber = subscriberPlate();
        ok(app(checkIn(subscriber, UUID.randomUUID().toString()), officer()));
        JsonNode free = ok(app(post("/api/parking/check-out").param("plate", subscriber)
                .param("paymentMethod", "SUBSCRIPTION"), officer()));
        assertEquals("SUBSCRIPTION", free.get("paymentMethod").asString());
    }

    // code == CONFLICT: uygulama "tekrar dene" düğmesi gösterir
    @Test
    void lock_conflict_is_retryable() throws Exception {
        String off = officer();
        String plate = plate();
        ok(app(checkIn(plate, UUID.randomUUID().toString()), off));
        FaultyDataSource.lockConflictOn("active_park_spots");
        refused(app(post("/api/parking/check-out").param("plate", plate), off), 409, "CONFLICT");
    }

    @Test
    void runaway_and_cancel_entry() throws Exception {
        String runner = plate();
        ok(app(checkIn(runner, UUID.randomUUID().toString()), officer()));
        assertShape("POST /parking/runaway", ok(app(post("/api/parking/runaway").param("plate", runner), officer())),
                "debt:num");
        refused(app(post("/api/parking/runaway").param("plate", runner), officer()), 409, "ALREADY_PROCESSED");

        String wrong = plate();
        ok(app(checkIn(wrong, UUID.randomUUID().toString()), officer()));
        refused(app(cancelEntry(wrong, "x"), officer()), 400, "VALIDATION_ERROR");
        ok(app(cancelEntry(wrong, "Yanlış plaka girildi"), officer()));
        refused(app(cancelEntry(plate(), "Yanlış plaka girildi"), officer()), 404, "VEHICLE_NOT_FOUND");
        assertTrue(stream(ok(app(get("/api/parking/filter").param("street", STREET), officer())))
                .noneMatch(v -> wrong.equals(v.get("currentPlate").asString())));
    }

    // =======================================================================================================
    // Geçmiş, kaçaklar, arama, vardiya özeti: screens/history_screen.dart, screens/dashboard_screen.dart
    // =======================================================================================================

    @Test
    void history_and_search() throws Exception {
        String paid = plate();
        ok(app(checkIn(paid, UUID.randomUUID().toString()), officer()));
        ok(app(post("/api/parking/check-out").param("plate", paid).param("paymentMethod", "CASH"), officer()));
        String runner = plate();
        ok(app(checkIn(runner, UUID.randomUUID().toString()), officer()));
        ok(app(post("/api/parking/runaway").param("plate", runner), officer()));

        JsonNode history = ok(app(get("/api/parking/history").param("street", STREET), officer()));
        for (JsonNode list : List.of(history,
                ok(app(get("/api/parking/history/search").param("plate", paid), officer())))) {
            JsonNode r = row(list, "licensePlate", paid);
            assertShape("GET /parking/history[/search] ödenen", r, "status:str", "licensePlate:str", "entryTime:time",
                    "exitTime:time", "fee:num", "paymentMethod:str", "paidMinutes:num", "zone.id:num",
                    "collectedByUsername:str");
            assertEquals("PAID", r.get("status").asString());
            assertEquals("CASH", r.get("paymentMethod").asString());
            assertEquals("tevfik", r.get("collectedByUsername").asString());
        }
        JsonNode r = row(history, "licensePlate", runner);
        assertShape("GET /parking/history kaçak", r, "status:str", "licensePlate:str", "entryTime:time",
                "exitTime:time", "fee:num", "paymentMethod:str?", "zone.id:num", "collectedByUsername:str");
        assertEquals("RUNAWAY", r.get("status").asString());

        // kayıt yoksa 404: uygulama boş liste gösterir, hata göstermez
        refused(app(get("/api/parking/history/search").param("plate", "ZZZZ0000"), officer()), 404, "NOT_FOUND");
    }

    // =======================================================================================================
    // Tutarlar ve abonelik: uygulama bunları olduğu gibi gösterir ve tahsil ettirir
    // (parking_map_screen.dart, vehicle_detail_screen.dart, history_screen.dart, dashboard_screen.dart)
    // =======================================================================================================

    @Test
    void money_and_subscription_values() throws Exception {
        String off = officer();
        // Gün boyu ücretli tarife: sonuç testin koştuğu saate bağlı olmaz
        activate(scheduleTariff("00:00", "00:00", false));
        try {
            JsonNode tariff = ok(app(get("/api/tariff/current"), null));
            assertEquals(25.0, tariff.get("small").get("firstHour").asDouble());
            assertEquals(15.0, tariff.get("small").get("extraHour").asDouble());
            assertEquals(50.0, tariff.get("large").get("firstHour").asDouble());
            assertEquals(30.0, tariff.get("large").get("extraHour").asDouble());
            assertEquals(5, tariff.get("freeMinutes").asInt());
            assertEquals("00:00", tariff.get("paidStart").asString());
            assertEquals("00:00", tariff.get("paidEnd").asString());
            JsonNode small = row(tariff.get("vehicleTypes"), "code", "SMALL");
            assertEquals(25.0, small.get("firstHour").asDouble());
            assertEquals(15.0, small.get("extraHour").asDouble());

            // 90 dakikalık Otomobil: ilk saat 25 + başlayan 1 ek saat 15 = 40
            String enteredAt = DateTimeFormatter.ISO_INSTANT.format(
                    Instant.now().minus(90, ChronoUnit.MINUTES).truncatedTo(ChronoUnit.SECONDS));
            long since = version(off);
            String payer = plate();
            String runner = plate();
            String member = subscriberPlate();
            for (String p : List.of(payer, runner, member)) {
                ok(app(checkIn(p, UUID.randomUUID().toString()).param("clientEntryTime", enteredAt), off));
            }

            JsonNode parked = ok(app(get("/api/parking/filter").param("street", STREET), off));
            assertFalse(row(parked, "currentPlate", payer).get("hasSubscription").asBoolean());
            assertTrue(row(parked, "currentPlate", member).get("hasSubscription").asBoolean());
            JsonNode entries = ok(app(get("/api/sync").param("since", String.valueOf(since)), off));
            assertFalse(event(entries, "VEHICLE_ENTERED", payer).get("payload").get("hasSubscription").asBoolean());
            assertTrue(event(entries, "VEHICLE_ENTERED", member).get("payload").get("hasSubscription").asBoolean());

            JsonNode preview = ok(app(get("/api/parking/fee-preview").param("plate", payer), off));
            assertEquals(40.0, preview.get("fee").asDouble(), preview.toString());
            assertEquals(90, preview.get("durationMinutes").asInt());
            assertEquals(90, preview.get("paidMinutes").asInt());
            assertEquals(0, preview.get("freeMinutes").asInt());
            assertFalse(preview.get("hasSubscription").asBoolean());
            assertTrue(stream(preview.get("segments")).allMatch(seg -> seg.get("paid").asBoolean()));
            JsonNode memberPreview = ok(app(get("/api/parking/fee-preview").param("plate", member), off));
            assertEquals(0.0, memberPreview.get("fee").asDouble());
            assertTrue(memberPreview.get("hasSubscription").asBoolean());

            JsonNode paid = ok(app(post("/api/parking/check-out").param("plate", payer)
                    .param("paymentMethod", "CASH"), off));
            assertEquals(40.0, paid.get("fee").asDouble());
            JsonNode free = ok(app(post("/api/parking/check-out").param("plate", member)
                    .param("paymentMethod", "CASH"), off));
            assertEquals(0.0, free.get("fee").asDouble());
            assertEquals("SUBSCRIPTION", free.get("paymentMethod").asString());
            JsonNode escaped = ok(app(post("/api/parking/runaway").param("plate", runner), off));
            assertEquals(40.0, escaped.get("debt").asDouble());

            JsonNode history = ok(app(get("/api/parking/history").param("street", STREET), off));
            assertEquals(40.0, row(history, "licensePlate", payer).get("fee").asDouble());
            assertEquals(90, row(history, "licensePlate", payer).get("paidMinutes").asInt());
            assertEquals(40.0, row(history, "licensePlate", runner).get("fee").asDouble());
            assertEquals(0.0, row(history, "licensePlate", member).get("fee").asDouble());

            // kaçan araç geri gelince borcu uyarı olarak gösterilir
            JsonNode back = ok(app(checkIn(runner, UUID.randomUUID().toString()), off));
            assertEquals(40.0, back.get("accumulatedDebt").asDouble());
        } finally {
            activate(scheduleTariff("08:00", "22:00", false));
        }
    }

    // =======================================================================================================
    // Listeler kırpılmaz: parking_map_screen.dart ve dashboard_screen.dart sayfalama bilmez
    // =======================================================================================================

    @Test
    void parked_list_is_complete() throws Exception {
        String off = officer();
        List<String> plates = new ArrayList<>();
        for (int i = 0; i < 120; i++) {
            String plate = "34TPL" + (100 + i);
            plates.add(plate);
            ok(app(checkIn(plate, UUID.randomUUID().toString()), off));
        }
        List<String> listed = strings(ok(app(get("/api/parking/filter").param("street", STREET), off)), "currentPlate");
        List<String> missing = plates.stream().filter(p -> !listed.contains(p)).toList();
        assertTrue(missing.isEmpty(), "ESKİ UYGULAMA SÖZLEŞMESİ BOZULDU: /parking/filter tam liste dönmeli; eksik "
                + missing.size() + " araç");
    }

    // Vardiya özeti bu listeden hesaplanır: en yeni 50 kayıt her zaman gelmeli (sınır büyüyebilir, küçülemez)
    @Test
    void history_returns_at_least_the_newest_fifty() throws Exception {
        List<String> newest = new ArrayList<>();
        for (int i = 0; i < 55; i++) {
            String plate = "34GCM" + (100 + i);
            if (i < 50) newest.add(plate);
            ParkingRecord r = new ParkingRecord(plate, StreetLocation.ALI_RIZA_OZKAY, null, "Merkez", "Bilecik",
                    LocalDateTime.now(clock).minusMinutes(i + 1));
            r.setExitTime(LocalDateTime.now(clock));
            r.setStatus(ParkingStatus.PAID);
            r.setFee(1.0);
            records.save(r);
        }
        List<String> listed = strings(ok(app(get("/api/parking/history").param("street", "ALI_RIZA_OZKAY"), admin())),
                "licensePlate");
        List<String> missing = newest.stream().filter(p -> !listed.contains(p)).toList();
        assertTrue(missing.isEmpty(), "ESKİ UYGULAMA SÖZLEŞMESİ BOZULDU: /parking/history en yeni 50 kaydı dönmeli; "
                + "eksik " + missing.size());
    }

    // =======================================================================================================
    // Lisans ve okunur mod: core/license.dart, widgets/license_banner.dart
    // =======================================================================================================

    @Test
    void license_status_and_read_only() throws Exception {
        String off = officer();
        String plate = plate();
        ok(app(checkIn(plate, UUID.randomUUID().toString()), off));
        LicenseInfo original = licenseService.current();
        LocalDate expiresOn = original.getExpiresOn();
        Integer grace = original.getGraceDays();
        String[] shape = {"state:str", "licensee:str", "expiresOn:date", "graceEndsOn:date", "daysLeft:num",
                "graceDaysLeft:num", "warningLevel:num?", "readOnly:bool", "message:str"};
        try {
            setLicense(LocalDate.now(clock).plusDays(3), 5);
            JsonNode active = ok(app(get("/api/license/status"), off));
            assertShape("GET /license/status ACTIVE", active, shape);
            assertEquals("ACTIVE", active.get("state").asString());
            assertEquals(7, active.get("warningLevel").asInt()); // uyarı bandı 7 ve 1'de çıkar
            assertEquals(3, active.get("daysLeft").asInt());

            setLicense(LocalDate.now(clock).minusDays(2), 5);
            JsonNode inGrace = ok(app(get("/api/license/status"), off));
            assertShape("GET /license/status GRACE", inGrace, shape);
            assertEquals("GRACE", inGrace.get("state").asString());
            assertFalse(inGrace.get("readOnly").asBoolean());

            setLicense(LocalDate.now(clock).minusDays(30), 5);
            JsonNode ro = ok(app(get("/api/license/status"), off));
            assertShape("GET /license/status READ_ONLY", ro, shape);
            assertEquals("READ_ONLY", ro.get("state").asString());
            assertTrue(ro.get("readOnly").asBoolean());

            for (MockHttpServletRequestBuilder write : List.of(
                    checkIn(plate(), UUID.randomUUID().toString()),
                    post("/api/parking/check-out").param("plate", plate),
                    post("/api/parking/runaway").param("plate", plate),
                    cancelEntry(plate, "Yanlış plaka girildi"))) {
                refused(app(write, off), 423, "READ_ONLY");
            }
            ok(app(get("/api/parking/filter").param("street", STREET), off));
        } finally {
            setLicense(expiresOn, grace);
        }
    }

    // =======================================================================================================
    // Sunucu yoğun: core/api_client.dart, core/live_sync.dart (503 + Retry-After, oturum KAPANMAZ)
    // =======================================================================================================

    @Test
    void database_down_on_a_list_is_503_with_retry_after() throws Exception {
        String off = officer();
        FaultyDataSource.databaseDown();
        MockHttpServletResponse res = send(app(get("/api/parking/filter").param("street", STREET), off));
        assertRefused(res, 503, "SERVICE_UNAVAILABLE");
        assertRetryAfter(res);
    }

    @Test
    void database_down_during_token_check_or_login_is_503_not_401() throws Exception {
        // hiç kimlikli istek yapmamış kullanıcı: token denetimi veritabanına gitmek zorunda (önbellek boş)
        newOfficer("sozlesme-yogun", 2L);
        String off = login("sozlesme-yogun", "test-secret-sozlesme-1");
        FaultyDataSource.databaseDown();
        for (MockHttpServletRequestBuilder req : List.of(
                app(get("/api/me"), off),
                app(get("/api/sync"), off),
                app(loginRequest("tevfik", "test-officer-pass"), null))) {
            MockHttpServletResponse res = send(req);
            assertRefused(res, 503, "SERVICE_UNAVAILABLE");
            assertRetryAfter(res);
        }
    }

    // =======================================================================================================
    // Canlı senkron: core/live_sync.dart (zarf ve SSE kareleri), main.dart (_onEvent),
    // core/spot_events.dart (araç olayı yükleri)
    // =======================================================================================================

    private static final String[] ENVELOPE = {
            "version:num", "type:str", "scope:str", "zoneId:num?", "street:str?", "at:time", "payload:obj"};

    @Test
    void vehicle_events_in_catch_up_and_stream() throws Exception {
        String off = officer();
        JsonNode base = ok(app(get("/api/sync"), off));
        assertShape("GET /sync", base, "version:num", "events:arr", "hasMore:bool", "resetRequired:bool");
        long since = base.get("version").asLong();
        MockHttpServletResponse sse = openStream(off, since);

        String exited = foreignPlate();
        ok(app(checkIn(exited, UUID.randomUUID().toString()).param("foreignPlate", "true")
                .param("foreignCountryCode", "D"), off));
        JsonNode record = ok(app(post("/api/parking/check-out").param("plate", exited), off));
        String runner = plate();
        ok(app(checkIn(runner, UUID.randomUUID().toString()), off));
        ok(app(post("/api/parking/runaway").param("plate", runner), off));
        String cancelled = plate();
        ok(app(checkIn(cancelled, UUID.randomUUID().toString()), off));
        ok(app(cancelEntry(cancelled, "Yanlış plaka girildi"), off));
        ok(app(post("/api/admin/records/" + record.get("id").asLong() + "/cancel")
                .contentType(MediaType.APPLICATION_JSON).content("{\"reason\":\"Yanlış kayıt\"}"), admin()));

        JsonNode sync = ok(app(get("/api/sync").param("since", String.valueOf(since)), off));
        assertShape("GET /sync?since", sync, "version:num", "events:arr", "hasMore:bool", "resetRequired:bool");
        assertShape("olay zarfı", sync.get("events"),
                Stream.of(ENVELOPE).map(f -> "[]." + f).toArray(String[]::new));
        assertFalse(sync.get("resetRequired").asBoolean());

        JsonNode entered = event(sync, "VEHICLE_ENTERED", exited);
        assertShape("VEHICLE_ENTERED", entered, "zoneId:num", "street:str", "payload.plate:str",
                "payload.entryTime:time", "payload.spotId:num", "payload.vehicleType:str", "payload.side:str",
                "payload.hasSubscription:bool", "payload.street:str", "payload.zoneId:num",
                "payload.foreignPlate:bool", "payload.foreignCountryCode:str");
        for (JsonNode e : List.of(entered, event(sync, "VEHICLE_EXITED", exited),
                event(sync, "VEHICLE_RUNAWAY", runner), event(sync, "VEHICLE_CANCELLED", cancelled),
                event(sync, "RECORD_CANCELLED", exited))) {
            // bölge süzgeci: scope == ZONE ve zoneId/street
            assertShape(e.get("type").asString(), e, "zoneId:num", "street:str", "payload.plate:str");
            assertEquals("ZONE", e.get("scope").asString());
            assertEquals(1, e.get("zoneId").asInt());
            assertEquals(STREET, e.get("street").asString());
        }
        // uygulama sürümü artmayan olayı atar
        long previous = since;
        for (JsonNode e : sync.get("events")) {
            assertTrue(e.get("version").asLong() > previous, "sürümler artan olmalı: " + sync);
            previous = e.get("version").asLong();
        }

        // Aynı olaylar canlı akışta: "event:" adı türle aynı, "data:" zarfın kendisi
        frame(sse, "HELLO");
        assertEquals("HELLO", frames(sse).get(0).name());
        for (String type : List.of("VEHICLE_ENTERED", "VEHICLE_EXITED", "VEHICLE_RUNAWAY", "VEHICLE_CANCELLED",
                "RECORD_CANCELLED")) {
            Frame f = frame(sse, type);
            assertShape("SSE " + type, f.data(), ENVELOPE);
            assertShape("SSE " + type, f.data(), "payload.plate:str");
            assertEquals(type, f.data().get("type").asString());
        }

        // sunucudan ileride bir sürüm: akışta RESET, /sync'te resetRequired
        long ahead = sync.get("version").asLong() + 1000;
        assertShape("SSE RESET", frame(openStream(off, ahead), "RESET").data(), "version:num");
        JsonNode reset = ok(app(get("/api/sync").param("since", String.valueOf(ahead)), off));
        assertShape("GET /sync (reset)", reset, "version:num", "events:arr", "hasMore:bool", "resetRequired:bool");
        assertTrue(reset.get("resetRequired").asBoolean());
        // uygulama bu sürümden devam eder
        assertEquals(sync.get("version").asLong(), reset.get("version").asLong());
    }

    @Test
    void heartbeat_arrives_before_the_app_gives_up() throws Exception {
        String off = officer();
        MockHttpServletResponse sse = openStream(off, version(off));
        frame(sse, "HELLO");
        Duration interval = runHeartbeat(sse);
        assertShape("SSE HEARTBEAT", frame(sse, "HEARTBEAT").data(), "version:num");
        assertTrue(interval.compareTo(MAX_HEARTBEAT_INTERVAL) <= 0,
                "ESKİ UYGULAMA SÖZLEŞMESİ BOZULDU: HEARTBEAT aralığı " + interval.toSeconds()
                        + " sn; uygulama 60 sn sessizlikte bağlantıyı keser");
    }

    /**
     * Sabit aralıklı zamanlanmış işleri çalıştırıp akışa HEARTBEAT yazanı bulur (sınıf ve metot adından bağımsız)
     * ve aralığını döndürür.
     */
    private Duration runHeartbeat(MockHttpServletResponse stream) throws Exception {
        for (ScheduledTaskHolder holder : schedulers) {
            for (ScheduledTask scheduled : holder.getScheduledTasks()) {
                if (!(scheduled.getTask() instanceof IntervalTask task)) continue;
                long before = heartbeats(stream);
                task.getRunnable().run();
                long deadline = System.nanoTime() + Duration.ofSeconds(3).toNanos();
                do {
                    if (heartbeats(stream) > before) return task.getIntervalDuration();
                    Thread.sleep(20);
                } while (System.nanoTime() < deadline);
            }
        }
        return fail("ESKİ UYGULAMA SÖZLEŞMESİ BOZULDU: akışa HEARTBEAT yazan sabit aralıklı iş yok");
    }

    private long heartbeats(MockHttpServletResponse stream) throws Exception {
        return frames(stream).stream().filter(f -> f.name().equals("HEARTBEAT")).count();
    }

    // TARIFF_UPDATED, VEHICLE_TYPES_UPDATED, LICENSE_UPDATED
    @Test
    void tariff_type_and_license_events() throws Exception {
        String off = officer();
        long since = version(off);

        long first = scheduleTariff("08:00", "22:00", true);
        JsonNode current = ok(app(get("/api/tariff/current"), null));
        String[] upcoming = Stream.of(TARIFF).filter(f -> !f.startsWith("upcoming"))
                .map(f -> "upcoming." + (f.startsWith("effectiveFrom") ? "effectiveFrom:time" : f))
                .toArray(String[]::new);
        assertShape("GET /tariff/current (zamanlanmış tarife var)", current, upcoming);
        JsonNode scheduled = last(ok(app(get("/api/sync").param("since", String.valueOf(since)), off)),
                "TARIFF_UPDATED");
        assertShape("TARIFF_UPDATED zarfı", scheduled, ENVELOPE);
        assertShape("TARIFF_UPDATED yükü", scheduled.get("payload"), TARIFF);
        assertShape("TARIFF_UPDATED yükü (upcoming)", scheduled.get("payload"), upcoming);
        assertEnabledPrices("TARIFF_UPDATED yükü (upcoming)", scheduled.get("payload").get("upcoming"));

        activate(first);
        JsonNode events = ok(app(get("/api/sync").param("since", String.valueOf(since)), off));
        assertShape("TARIFF_UPDATED yükü (yürürlükte)", last(events, "TARIFF_UPDATED").get("payload"), TARIFF);
        assertEnabledPrices("TARIFF_UPDATED yükü (yürürlükte)", last(events, "TARIFF_UPDATED").get("payload"));
        JsonNode types = last(events, "VEHICLE_TYPES_UPDATED").get("payload");
        assertShape("VEHICLE_TYPES_UPDATED", types,
                Stream.of(VEHICLE_TYPES).map(f -> "vehicleTypes" + f).toArray(String[]::new));
        assertTrue(strings(types.get("vehicleTypes"), "code").contains("MOTORCYCLE"));

        activate(scheduleTariff("08:00", "22:00", false)); // motosiklet yeniden kapalı: diğer testler bunu bekler

        LicenseInfo l = licenseService.current();
        licenseService.update(l.getExpiresOn(), l.getGraceDays(), null, null);
        // uygulama yalnızca türe bakar ve /license/status'ü yeniden çeker
        assertShape("LICENSE_UPDATED", last(ok(app(get("/api/sync").param("since", String.valueOf(since)), off)),
                "LICENSE_UPDATED"), ENVELOPE);
    }

    // USER_UPDATED, USER_DEACTIVATED
    @Test
    void user_events() throws Exception {
        User user = newOfficer("sozlesme-olay", 2L);
        String token = login("sozlesme-olay", "test-secret-sozlesme-1");
        long since = version(token);

        ok(app(put("/api/admin/users/" + user.getId() + "/zone").contentType(MediaType.APPLICATION_JSON)
                .content("{\"zoneId\":3}"), admin()));
        JsonNode updated = last(ok(app(get("/api/sync").param("since", String.valueOf(since)), token)),
                "USER_UPDATED");
        assertShape("USER_UPDATED", updated, ENVELOPE);
        assertShape("USER_UPDATED", updated, "targetUserId:num", "payload.username:str", "payload.role:str",
                "payload.zoneId:num");
        assertEquals("sozlesme-olay", updated.get("payload").get("username").asString());
        assertEquals("OFFICER", updated.get("payload").get("role").asString());

        // sunucu saha değişince akışı kapatabilir; uygulama yeniden açar (live_sync.dart), test de öyle yapar
        MockHttpServletResponse sse = openStream(token, version(token));
        frame(sse, "HELLO");
        ok(app(put("/api/admin/users/" + user.getId() + "/active").contentType(MediaType.APPLICATION_JSON)
                .content("{\"active\":false}"), admin()));
        // kullanıcı artık /sync çağıramaz: olay yalnızca açık akıştan ulaşır
        Frame off = frame(sse, "USER_DEACTIVATED");
        assertShape("SSE USER_DEACTIVATED", off.data(), ENVELOPE);
        assertEquals("USER_DEACTIVATED", off.data().get("type").asString());
        refused(app(get("/api/me"), token), 401, "UNAUTHORIZED");
    }

    // ---- istek yardımcıları --------------------------------------------------------------------------------

    /** Uygulamanın her isteğe eklediği başlıklar (core/api_client.dart, core/app_info.dart). */
    private static MockHttpServletRequestBuilder app(MockHttpServletRequestBuilder b, String token) {
        b.header("X-Device-Id", "0123456789abcdef0123456789abcdef")
                .header("X-App-Version", "1.0.1+10")
                .header("X-Device", "Test / Android 15");
        if (token != null) b.header("Authorization", "Bearer " + token);
        return b;
    }

    private static MockHttpServletRequestBuilder loginRequest(String user, String pass) {
        return post("/api/auth/login").contentType(MediaType.APPLICATION_JSON)
                .content("{\"username\":\"" + user + "\",\"password\":\"" + pass + "\"}");
    }

    private static MockHttpServletRequestBuilder passwordChange(String current, String next) {
        return post("/api/me/password").contentType(MediaType.APPLICATION_JSON)
                .content("{\"currentPassword\":\"" + current + "\",\"newPassword\":\"" + next + "\"}");
    }

    private static MockHttpServletRequestBuilder checkIn(String plate, String requestId) {
        return post("/api/parking/check-in").param("plate", plate).param("street", STREET)
                .param("checkInRequestId", requestId);
    }

    private static MockHttpServletRequestBuilder cancelEntry(String plate, String reason) {
        return post("/api/parking/spots/cancel").param("plate", plate)
                .contentType(MediaType.APPLICATION_JSON).content("{\"reason\":\"" + reason + "\"}");
    }

    private MockHttpServletResponse send(MockHttpServletRequestBuilder req) throws Exception {
        return mvc.perform(req).andReturn().getResponse();
    }

    private JsonNode json(MockHttpServletResponse res) throws Exception {
        return mapper.readTree(res.getContentAsString(StandardCharsets.UTF_8));
    }

    /** Uygulama başarıda her 2xx'i kabul eder; /sync (ve /events) için yalnız 200'ü (core/live_sync.dart). */
    private JsonNode ok(MockHttpServletRequestBuilder req) throws Exception {
        var result = mvc.perform(req).andReturn();
        MockHttpServletResponse res = result.getResponse();
        assertTrue(res.getStatus() >= 200 && res.getStatus() < 300,
                () -> result.getRequest().getMethod() + " " + result.getRequest().getRequestURI()
                        + " -> " + res.getStatus() + " " + new String(res.getContentAsByteArray(), StandardCharsets.UTF_8));
        if (result.getRequest().getRequestURI().equals("/api/sync")) {
            assertEquals(200, res.getStatus(), "ESKİ UYGULAMA SÖZLEŞMESİ BOZULDU: /sync yalnız 200 dönmeli");
        }
        return json(res);
    }

    private JsonNode refused(MockHttpServletRequestBuilder req, int status, String code) throws Exception {
        return assertRefused(send(req), status, code);
    }

    private JsonNode assertRefused(MockHttpServletResponse res, int status, String code) throws Exception {
        String body = res.getContentAsString(StandardCharsets.UTF_8);
        assertEquals(status, res.getStatus(), "beklenen " + status + " " + code + ", gelen: " + body);
        JsonNode node = mapper.readTree(body);
        assertShape(status + " " + code, node, "error:str", "code:str");
        assertEquals(code, node.get("code").asString(), body);
        return node;
    }

    private static void assertRetryAfter(MockHttpServletResponse res) {
        String value = res.getHeader("Retry-After");
        assertNotNull(value, "Retry-After başlığı yok");
        assertTrue(value.matches("\\d+"), "Retry-After saniye olmalı: " + value);
    }

    private String login(String user, String pass) throws Exception {
        return ok(app(loginRequest(user, pass), null)).get("token").asString();
    }

    // Giriş IP sınırı yüzünden token'lar paylaşılır
    private String officer() throws Exception {
        return cached("tevfik", "test-officer-pass");
    }

    private String admin() throws Exception {
        return cached("admin", "test-admin-pass");
    }

    private String cached(String user, String pass) throws Exception {
        String token = TOKENS.get(user);
        if (token == null) TOKENS.put(user, token = login(user, pass));
        return token;
    }

    // ---- veri yardımcıları ---------------------------------------------------------------------------------

    private static int plateSeq = 100;

    private static synchronized String plate() {
        return "34SZL" + (plateSeq++);
    }

    private static synchronized String foreignPlate() {
        return "DXY" + (plateSeq++);
    }

    private User newOfficer(String name, long zoneId) {
        return users.save(new User(name, passwordEncoder.encode("test-secret-sozlesme-1"), Role.OFFICER,
                zones.findById(zoneId).orElseThrow()));
    }

    private String subscriberPlate() throws Exception {
        String plate = plate();
        ok(app(post("/api/subscription/create").contentType(MediaType.APPLICATION_JSON)
                .content("{\"licensePlate\":\"" + plate
                        + "\",\"vehicleType\":\"SMALL\",\"ownerName\":\"Test\",\"ownerPhone\":\"0\"}"), admin()));
        return plate;
    }

    private void oldRunawayDebt(String plate, double fee) {
        ParkingRecord r = new ParkingRecord(plate, StreetLocation.CUMHURIYET, null, "Merkez", "Bilecik",
                LocalDateTime.now(clock).minusDays(2));
        r.setExitTime(LocalDateTime.now(clock).minusDays(1));
        r.setStatus(ParkingStatus.RUNAWAY);
        r.setFee(fee);
        r.setDebtPaid(false);
        records.save(r);
    }

    private void setLicense(LocalDate expiresOn, int grace) {
        LicenseInfo l = licenseService.current();
        l.setExpiresOn(expiresOn);
        l.setGraceDays(grace);
        licenses.save(l);
        licenseService.evictCache();
    }

    private long scheduleTariff(String paidStart, String paidEnd, boolean motorcycle) throws Exception {
        String draft = "{\"freeMinutes\":5,\"paidStart\":\"" + paidStart + "\",\"paidEnd\":\"" + paidEnd
                + "\",\"vehicleTypes\":["
                + "{\"code\":\"SMALL\",\"enabled\":true,\"firstHour\":25,\"extraHour\":15,\"subscriptionMonthly\":2500},"
                + "{\"code\":\"LARGE\",\"enabled\":true,\"firstHour\":50,\"extraHour\":30,\"subscriptionMonthly\":3000},"
                + "{\"code\":\"MOTORCYCLE\",\"enabled\":" + motorcycle
                + ",\"firstHour\":10,\"extraHour\":5,\"subscriptionMonthly\":800}]}";
        long id = ok(app(post("/api/admin/tariffs").contentType(MediaType.APPLICATION_JSON).content(draft), admin()))
                .get("id").asLong();
        String at = LocalDateTime.now(clock).plusDays(1).truncatedTo(ChronoUnit.SECONDS)
                .format(DateTimeFormatter.ISO_LOCAL_DATE_TIME);
        ok(app(post("/api/admin/tariffs/" + id + "/schedule").contentType(MediaType.APPLICATION_JSON)
                .content("{\"effectiveFrom\":\"" + at + "\",\"password\":\"test-admin-pass\"}"), admin()));
        return id;
    }

    /** Zamanı gelmiş gibi yapıp zamanlanmış tarifeyi yürürlüğe alır. */
    private void activate(long id) {
        Tariff t = tariffs.findById(id).orElseThrow();
        t.setEffectiveFrom(LocalDateTime.now(clock).minusMinutes(1));
        tariffs.save(t);
        tariffService.activateDue();
    }

    /** Etkin her tipte fiyat dolu olmalı (null gelirse uygulama sessizce yanlış tahmin gösterir). */
    private static void assertEnabledPrices(String where, JsonNode tariff) {
        List<JsonNode> enabled = stream(tariff.get("vehicleTypes")).filter(v -> v.get("enabled").asBoolean()).toList();
        assertTrue(enabled.size() >= 2, where + ": etkin araç tipleri eksik " + tariff);
        for (JsonNode v : enabled) {
            assertShape(where + " " + v.get("code").asString(), v,
                    "firstHour:num", "extraHour:num", "subscriptionMonthly:num");
        }
    }

    // ---- yanıt yardımcıları --------------------------------------------------------------------------------

    private static Stream<JsonNode> stream(JsonNode array) {
        List<JsonNode> items = new ArrayList<>();
        array.forEach(items::add);
        return items.stream();
    }

    private static List<String> strings(JsonNode array, String field) {
        return stream(array).map(n -> n.get(field).asString()).toList();
    }

    private static JsonNode row(JsonNode array, String field, String value) {
        return stream(array).filter(n -> n.has(field) && value.equals(n.get(field).asString())).findFirst()
                .orElseGet(() -> fail("ESKİ UYGULAMA SÖZLEŞMESİ BOZULDU: '" + field + "' alanı " + value
                        + " olan satır yok: " + array));
    }

    private static JsonNode event(JsonNode sync, String type, String plate) {
        return stream(sync.get("events"))
                .filter(e -> type.equals(e.path("type").asString()) && e.path("payload").has("plate")
                        && plate.equals(e.get("payload").get("plate").asString()))
                .findFirst()
                .orElseGet(() -> fail("ESKİ UYGULAMA SÖZLEŞMESİ BOZULDU: " + type + " olayı (payload.plate="
                        + plate + ") yok: " + sync));
    }

    private static JsonNode last(JsonNode sync, String type) {
        return stream(sync.get("events")).filter(e -> type.equals(e.path("type").asString()))
                .reduce((a, b) -> b)
                .orElseGet(() -> fail("ESKİ UYGULAMA SÖZLEŞMESİ BOZULDU: " + type + " olayı yok: " + sync));
    }

    private long version(String token) throws Exception {
        return ok(app(get("/api/sync"), token)).get("version").asLong();
    }

    // ---- SSE -----------------------------------------------------------------------------------------------

    private record Frame(String name, JsonNode data) {}

    private MockHttpServletResponse openStream(String token, long since) throws Exception {
        return mvc.perform(app(get("/api/events").param("since", String.valueOf(since))
                        .header("Accept", "text/event-stream").header("Cache-Control", "no-cache"), token))
                .andExpect(request().asyncStarted())
                .andExpect(status().isOk())
                .andReturn().getResponse();
    }

    /** core/live_sync.dart ile aynı okuma: boş satır kareyi bitirir, "alan: değer". */
    private List<Frame> frames(MockHttpServletResponse stream) throws Exception {
        List<Frame> out = new ArrayList<>();
        String name = null;
        StringBuilder data = new StringBuilder();
        String text = stream.getContentAsString(StandardCharsets.UTF_8);
        // yalnız tamamlanmış kareler (boş satırla biten): başka parçacık yazarken yarım kare okunmasın
        for (String line : text.substring(0, text.lastIndexOf("\n\n") + 1).split("\n", -1)) {
            if (line.isEmpty()) {
                if (name != null) out.add(new Frame(name, mapper.readTree(data.toString())));
                name = null;
                data.setLength(0);
                continue;
            }
            int colon = line.indexOf(':');
            if (colon <= 0) continue;
            String value = line.substring(colon + 1);
            if (value.startsWith(" ")) value = value.substring(1);
            if (line.startsWith("event:")) name = value;
            else if (line.startsWith("data:")) data.append(value);
        }
        return out;
    }

    /** Kare gelene kadar akışı yeniden okur (en çok {@link #FRAME_WAIT}). */
    private Frame frame(MockHttpServletResponse stream, String name) throws Exception {
        long deadline = System.nanoTime() + FRAME_WAIT.toNanos();
        while (true) {
            List<Frame> frames = frames(stream);
            Optional<Frame> found = frames.stream().filter(f -> f.name().equals(name)).findFirst();
            if (found.isPresent()) return found.get();
            if (System.nanoTime() > deadline) {
                return fail("ESKİ UYGULAMA SÖZLEŞMESİ BOZULDU: akışta " + name + " karesi yok: "
                        + frames.stream().map(Frame::name).toList());
            }
            Thread.sleep(20);
        }
    }
}

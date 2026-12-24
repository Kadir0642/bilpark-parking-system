package com.bilpark.backend.postgres;

import com.bilpark.backend.common.RetryLaterException;
import com.bilpark.backend.model.PaymentMethod;
import com.bilpark.backend.model.Role;
import com.bilpark.backend.model.StreetLocation;
import com.bilpark.backend.model.SyncEvent;
import com.bilpark.backend.model.SyncEventType;
import com.bilpark.backend.model.User;
import com.bilpark.backend.model.Zone;
import com.bilpark.backend.repository.ParkSpotRepository;
import com.bilpark.backend.repository.SyncEventRepository;
import com.bilpark.backend.repository.UserRepository;
import com.bilpark.backend.repository.ZoneRepository;
import com.bilpark.backend.service.ParkingService;
import com.bilpark.backend.sync.ChangePublisher;
import com.bilpark.backend.sync.SyncService;
import com.bilpark.backend.sync.SyncViewer;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.Timeout;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.web.server.LocalServerPort;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import org.springframework.transaction.support.TransactionSynchronization;
import org.springframework.transaction.support.TransactionSynchronizationManager;
import org.springframework.transaction.support.TransactionTemplate;
import org.testcontainers.junit.jupiter.Container;
import org.testcontainers.junit.jupiter.Testcontainers;
import org.testcontainers.postgresql.PostgreSQLContainer;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

import javax.sql.DataSource;
import java.net.http.HttpResponse;
import java.sql.Connection;
import java.sql.Statement;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.TreeMap;
import java.util.TreeSet;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;

import static org.junit.jupiter.api.Assertions.*;

/**
 * Event versions follow commit order on real PostgreSQL. Clients keep one cursor: they drop every event whose
 * version is not above it and ask "since" it, so an event that becomes visible below a version somebody has
 * already seen is lost for good.
 */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT)
@ActiveProfiles("test")
@Testcontainers(disabledWithoutDocker = true)
@Timeout(120)
class EventOrderPostgresTest {

    @Container
    static PostgreSQLContainer postgres = new PostgreSQLContainer("postgres:16-alpine");

    @DynamicPropertySource
    static void props(DynamicPropertyRegistry r) {
        r.add("spring.datasource.url", postgres::getJdbcUrl);
        r.add("spring.datasource.username", postgres::getUsername);
        r.add("spring.datasource.password", postgres::getPassword);
        r.add("spring.datasource.driver-class-name", () -> "org.postgresql.Driver");
        r.add("spring.jpa.database-platform", () -> "org.hibernate.dialect.PostgreSQLDialect");
        r.add("spring.flyway.enabled", () -> "true");
        r.add("spring.jpa.hibernate.ddl-auto", () -> "validate");
    }

    @LocalServerPort int port;
    @Autowired ChangePublisher publisher;
    @Autowired SyncService syncService;
    @Autowired SyncEventRepository events;
    @Autowired ParkingService parkingService;
    @Autowired UserRepository userRepository;
    @Autowired ZoneRepository zoneRepository;
    @Autowired TransactionTemplate tx;
    @Autowired JsonMapper mapper;
    @Autowired DataSource dataSource;
    @Autowired JdbcTemplate jdbc;
    @Autowired ParkSpotRepository spots;

    private static final SyncViewer ADMIN = new SyncViewer(1L, Role.ADMIN, null, null);

    private final ExecutorService pool = Executors.newCachedThreadPool();

    @AfterEach
    void stopPool() {
        pool.shutdownNow();
    }

    /** What the installed clients do with /api/sync: apply the visible events, then move the cursor to "version". */
    private final class PollingClient {
        long cursor = syncService.latestVersionFromDb();
        final TreeSet<Long> seen = new TreeSet<>();

        void poll() {
            long latest = syncService.latestVersionFromDb();
            for (SyncEvent e : syncService.visibleAfter(cursor, ADMIN).events()) {
                assertTrue(e.getId() > cursor);
                seen.add(e.getId());
                cursor = e.getId();
            }
            cursor = Math.max(cursor, latest);
        }
    }

    /**
     * Transaction "first" has written its event and is about to commit; "second" publishes and commits meanwhile.
     * "first" waits until "second" is through, or 1.5 s when the server makes "second" wait for "first".
     */
    private void overlap(String first, String second, Runnable whileFirstIsOpen) throws Exception {
        CountDownLatch firstWritten = new CountDownLatch(1);
        CountDownLatch secondDone = new CountDownLatch(1);
        Future<?> a = pool.submit(() -> tx.executeWithoutResult(s -> {
            enter(first);
            // registered last: runs after everything the publisher does before the commit
            TransactionSynchronizationManager.registerSynchronization(new TransactionSynchronization() {
                @Override
                public void beforeCommit(boolean readOnly) {
                    firstWritten.countDown();
                    try {
                        secondDone.await(1500, TimeUnit.MILLISECONDS);
                        pool.submit(whileFirstIsOpen).get(20, TimeUnit.SECONDS); // not on this connection
                    } catch (Exception e) {
                        throw new IllegalStateException(e);
                    }
                }
            });
        }));
        assertTrue(firstWritten.await(20, TimeUnit.SECONDS));
        Future<?> b = pool.submit(() -> {
            tx.executeWithoutResult(s -> enter(second));
            secondDone.countDown();
        });
        a.get(30, TimeUnit.SECONDS);
        b.get(30, TimeUnit.SECONDS);
    }

    private void enter(String plate) {
        publisher.zoneEvent(SyncEventType.VEHICLE_ENTERED, 1L, StreetLocation.TEVFIK_BEY, Map.of("plate", plate));
    }

    @Test
    void liveClientReceivesBothEventsOfOverlappingTransactions() throws Exception {
        try (LiveClient phone = LiveClient.officer(port, mapper)) {
            phone.connect(syncService.latestVersionFromDb());
            overlap("34LIVE1", "34LIVE2", () -> { });
            phone.awaitApplied("34LIVE1");
            phone.awaitApplied("34LIVE2");
            assertEquals(List.of(), phone.dropped(), "events thrown away because of an older version");
        }
    }

    @Test
    void catchUpNeverSkipsAnEventThatCommitsLate() throws Exception {
        PollingClient client = new PollingClient();
        long before = client.cursor;
        overlap("34SYNC1", "34SYNC2", client::poll);
        client.poll();
        List<Long> committed = events.findAll().stream().map(SyncEvent::getId).filter(id -> id > before).sorted().toList();
        assertEquals(2, committed.size());
        assertEquals(committed, List.copyOf(client.seen));
    }

    /** Several events of one transaction keep their order and arrive together. */
    @Test
    void eventsOfOneTransactionKeepTheirOrder() throws Exception {
        PollingClient client = new PollingClient();
        long before = client.cursor;
        tx.executeWithoutResult(s -> {
            for (String p : List.of("34ORD1", "34ORD2", "34ORD3")) enter(p);
        });
        assertEquals(List.of("34ORD1", "34ORD2", "34ORD3"), syncService.visibleAfter(before, ADMIN).events().stream()
                .map(e -> mapper.readTree(e.getPayload()).get("plate").asString()).toList());
    }

    /** The event row was already inserted when the transaction fails: no row, no frame, and the lock is free again. */
    @Test
    void failureAfterTheInsertLeavesNoEvent() throws Exception {
        try (LiveClient phone = LiveClient.officer(port, mapper)) {
            phone.connect(syncService.latestVersionFromDb());
            assertThrows(IllegalStateException.class, () -> tx.executeWithoutResult(s -> {
                enter("34FAIL1");
                TransactionSynchronizationManager.registerSynchronization(new TransactionSynchronization() {
                    @Override
                    public void beforeCommit(boolean readOnly) {
                        throw new IllegalStateException("fails after the event insert");
                    }
                });
            }));
            enter("34FAIL2");
            phone.awaitApplied("34FAIL2");
            assertEquals(1, phone.applied().size());
            assertTrue(events.findAll().stream().noneMatch(e -> e.getPayload().contains("34FAIL1")));
        }
    }

    /** A holder that never commits costs the others a 503 with Retry-After and no data, not an endless wait. */
    @Test
    void writersGiveUpWaitingForAStuckHolder() throws Exception {
        long before = events.count();
        try (Connection stuck = dataSource.getConnection(); Statement st = stuck.createStatement()) {
            stuck.setAutoCommit(false);
            st.execute("SELECT pg_advisory_xact_lock(" + 0x42494C5041524BL + ")");
            User admin = userRepository.findByUsername("admin").orElseThrow();
            Zone z = zoneRepository.findAll().get(0);
            RetryLaterException ex = assertThrows(RetryLaterException.class, () ->
                    parkingService.checkInVehicle("34STK001", "SMALL", z.getStreet(), "LEFT", z.getId(), admin));
            assertEquals(503, ex.getStatus().value());
            stuck.rollback();
        }
        assertEquals(before, events.count());
        assertTrue(spots.findByCurrentPlate("34STK001").isEmpty());
        assertEquals("0", jdbc.queryForObject("SHOW lock_timeout", String.class), "limits are transaction-local");
    }

    @Test
    void emptyListCarriesTheVersionToo() throws Exception {
        spots.deleteAll(); // left by the other tests
        enter("34EMP1");
        try (LiveClient phone = LiveClient.officer(port, mapper)) {
            HttpResponse<String> r = phone.get("/parking/filter?street=CUMHURIYET");
            assertEquals("[]", r.body());
            assertEquals(String.valueOf(events.latestVersion()), r.headers().firstValue("X-Sync-Version").orElseThrow());
        }
    }

    /**
     * The algorithm of docs/api-canli-senkron.md: list + newer events, never a second read because of an event.
     * Lists are requested again and again while vehicles come and go; after every one of them, and at the end, the
     * phone must show exactly what the database holds.
     */
    @Test
    void listPlusEventsStaysEqualToTheDatabase() throws Exception {
        User admin = userRepository.findByUsername("admin").orElseThrow();
        ListModel list = new ListModel();
        try (LiveClient phone = LiveClient.officer(port, mapper)) {
            phone.onApplied(list::onEvent);
            phone.connect(syncService.latestVersionFromDb());
            list.fetch(phone);

            List<Future<?>> devices = new ArrayList<>();
            for (int d = 0; d < 6; d++) {
                int device = d;
                devices.add(pool.submit(() -> {
                    for (int i = 0; i < 20; i++) {
                        String plate = "34LS" + (1000 + device * 100 + i);
                        parkingService.checkInVehicle(plate, "SMALL", StreetLocation.TEVFIK_BEY, "LEFT", 1L, admin);
                        if (i % 4 == 1) parkingService.markAsRunaway(plate, admin);
                        else if (i % 4 == 2) parkingService.cancelActiveEntry(plate, "yanlış giriş", admin, null);
                        else if (i % 4 == 3) {
                            parkingService.checkOutVehicle(plate, PaymentMethod.CASH, admin, null);
                            // same plate, new row: an old exit must not remove it
                            parkingService.checkInVehicle(plate, "SMALL", StreetLocation.TEVFIK_BEY, "LEFT", 1L, admin);
                        }
                    }
                }));
            }
            while (!devices.stream().allMatch(Future::isDone)) list.fetch(phone);
            for (Future<?> f : devices) f.get(60, TimeUnit.SECONDS);

            enter("34LSEND");
            phone.awaitApplied("34LSEND");
            Map<Long, JsonNode> expected = new TreeMap<>();
            for (JsonNode n : mapper.readTree(phone.get("/parking/filter?street=TEVFIK_BEY").body())) {
                expected.put(n.get("id").asLong(), n);
            }
            assertEquals(6 * 10, expected.values().stream()
                    .filter(n -> n.get("currentPlate").asString().startsWith("34LS")).count());
            assertEquals(expected, list.rows());
        }
    }

    /** Section 5 of the contract, without the fallbacks for an old server. */
    private final class ListModel {
        private Map<Long, JsonNode> rows = new TreeMap<>();
        private final Set<Long> removed = new HashSet<>();
        private final List<JsonNode> buffer = new ArrayList<>();
        private boolean fetching;
        private long version;

        synchronized void onEvent(JsonNode e) {
            if (fetching) buffer.add(e);
            apply(e);
        }

        private void apply(JsonNode e) {
            JsonNode p = e.get("payload");
            if ("VEHICLE_ENTERED".equals(e.get("type").asString())) {
                JsonNode spot = p.get("spot");
                if (spot == null || e.get("version").asLong() <= version) return; // null: bare test event
                long id = spot.get("id").asLong();
                if (!removed.contains(id)) rows.put(id, spot);
            } else if (p.get("spotId") != null) {
                removed.add(p.get("spotId").asLong());
                rows.remove(p.get("spotId").asLong());
            }
        }

        void fetch(LiveClient phone) throws Exception {
            synchronized (this) {
                buffer.clear();
                fetching = true;
            }
            HttpResponse<String> r = phone.get("/parking/filter?street=TEVFIK_BEY");
            assertEquals(200, r.statusCode(), r.body());
            synchronized (this) {
                version = r.headers().firstValueAsLong("X-Sync-Version").orElseThrow();
                rows = new TreeMap<>();
                for (JsonNode n : mapper.readTree(r.body())) {
                    if (!removed.contains(n.get("id").asLong())) rows.put(n.get("id").asLong(), n);
                }
                buffer.forEach(this::apply);
                buffer.clear();
                fetching = false;
            }
        }

        synchronized Map<Long, JsonNode> rows() {
            return new TreeMap<>(rows);
        }
    }

    /** 8 devices enter and check out vehicles while a client keeps catching up: every committed event is seen. */
    @Test
    void parallelWorkIsSeenCompletely() throws Exception {
        PollingClient client = new PollingClient();
        long before = client.cursor;
        AtomicBoolean running = new AtomicBoolean(true);
        Future<?> poller = pool.submit(() -> {
            while (running.get()) client.poll();
        });

        User admin = userRepository.findByUsername("admin").orElseThrow();
        List<Zone> zones = zoneRepository.findAll();
        List<Future<?>> devices = new ArrayList<>();
        for (int d = 0; d < 8; d++) {
            int device = d;
            devices.add(pool.submit(() -> {
                for (int i = 0; i < 15; i++) {
                    Zone z = zones.get((device + i) % zones.size());
                    String plate = "34PA" + (1000 + device * 100 + i);
                    parkingService.checkInVehicle(plate, "SMALL", z.getStreet(), "LEFT", z.getId(), admin);
                    if (i % 3 != 0) parkingService.checkOutVehicle(plate, PaymentMethod.CASH, admin, "dev-" + device);
                }
            }));
        }
        for (Future<?> f : devices) f.get(90, TimeUnit.SECONDS);
        running.set(false);
        poller.get(30, TimeUnit.SECONDS);
        client.poll();

        List<Long> committed = events.findAll().stream().map(SyncEvent::getId).filter(id -> id > before).sorted().toList();
        assertEquals(8 * (15 + 10), committed.size());
        assertEquals(committed, List.copyOf(client.seen));
    }
}

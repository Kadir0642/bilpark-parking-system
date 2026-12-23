package com.bilpark.backend.postgres;

import com.bilpark.backend.model.PaymentMethod;
import com.bilpark.backend.model.Role;
import com.bilpark.backend.model.StreetLocation;
import com.bilpark.backend.model.SyncEvent;
import com.bilpark.backend.model.SyncEventType;
import com.bilpark.backend.model.User;
import com.bilpark.backend.model.Zone;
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
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import org.springframework.transaction.support.TransactionSynchronization;
import org.springframework.transaction.support.TransactionSynchronizationManager;
import org.springframework.transaction.support.TransactionTemplate;
import org.testcontainers.junit.jupiter.Container;
import org.testcontainers.junit.jupiter.Testcontainers;
import org.testcontainers.postgresql.PostgreSQLContainer;
import tools.jackson.databind.json.JsonMapper;

import java.util.ArrayList;
import java.util.List;
import java.util.Map;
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

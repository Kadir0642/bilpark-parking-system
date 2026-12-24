package com.bilpark.backend.postgres;

import com.bilpark.backend.common.ApiException;
import com.bilpark.backend.common.IntegrityViolations;
import com.bilpark.backend.common.Overload;
import com.bilpark.backend.model.ParkingRecord;
import com.bilpark.backend.model.ParkingStatus;
import com.bilpark.backend.model.PaymentMethod;
import com.bilpark.backend.model.Role;
import com.bilpark.backend.model.StreetLocation;
import com.bilpark.backend.model.User;
import com.bilpark.backend.repository.ParkingRecordRepository;
import com.bilpark.backend.repository.UserRepository;
import com.bilpark.backend.repository.ZoneRepository;
import com.bilpark.backend.service.ParkingService;
import com.bilpark.backend.service.RecordSummaryService;
import com.bilpark.backend.service.ShiftService;
import com.zaxxer.hikari.HikariDataSource;
import org.flywaydb.core.Flyway;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;
import org.testcontainers.junit.jupiter.Container;
import org.testcontainers.junit.jupiter.Testcontainers;
import org.testcontainers.postgresql.PostgreSQLContainer;

import java.time.LocalDate;
import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.Callable;
import java.util.concurrent.CyclicBarrier;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;

import static org.junit.jupiter.api.Assertions.*;

/** Row locks, deadlocks and the driver's socket timeout only show their real behaviour on PostgreSQL. */
@SpringBootTest
@ActiveProfiles("test")
@Testcontainers(disabledWithoutDocker = true)
class ServerHardeningPostgresTest {

    private static final int SOCKET_TIMEOUT_S = 3; // production: 60
    private static final int SLOW_S = 6;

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
        r.add("DB_SOCKET_TIMEOUT_S", () -> SOCKET_TIMEOUT_S);
    }

    @Autowired ParkingService parkingService;
    @Autowired ShiftService shiftService;
    @Autowired RecordSummaryService summaries;
    @Autowired ParkingRecordRepository records;
    @Autowired UserRepository users;
    @Autowired ZoneRepository zones;
    @Autowired JdbcTemplate jdbc;
    @Autowired Flyway flyway;
    @Autowired PlatformTransactionManager txManager;

    private User officer() {
        String name = "p_" + UUID.randomUUID().toString().substring(0, 12);
        return users.save(new User(name, "x", Role.OFFICER, zones.findAll().get(0)));
    }

    private ParkingRecord record(User by, ParkingStatus status, PaymentMethod method, double fee) {
        LocalDateTime noon = LocalDate.now(com.bilpark.backend.config.ClockConfig.ZONE).atTime(12, 0);
        ParkingRecord r = new ParkingRecord("34PG1234", StreetLocation.TEVFIK_BEY, zones.findAll().get(0), "Merkez",
                "Bilecik", noon.minusHours(1));
        r.setExitTime(noon);
        r.setStatus(status);
        r.setPaymentMethod(method);
        r.setFee(fee);
        r.setDebtPaid(status != ParkingStatus.RUNAWAY);
        r.setCollectedBy(by);
        return records.save(r);
    }

    /** Starts both at the same moment; returns each outcome (null = success, else the exception). */
    private static List<Throwable> race(Callable<?> a, Callable<?> b) throws Exception {
        ExecutorService pool = Executors.newFixedThreadPool(2);
        CyclicBarrier barrier = new CyclicBarrier(2);
        try {
            List<Future<Throwable>> fs = new ArrayList<>();
            for (Callable<?> task : List.of(a, b)) {
                fs.add(pool.submit(() -> {
                    barrier.await();
                    try {
                        task.call();
                        return null;
                    } catch (Throwable t) {
                        return t;
                    }
                }));
            }
            List<Throwable> out = new ArrayList<>();
            for (Future<Throwable> f : fs) out.add(f.get());
            return out;
        } finally {
            pool.shutdownNow();
        }
    }

    @Test
    void doubleCancelWritesOneAuditRowAndOneEvent() throws Exception {
        User admin = users.findByUsername("admin").orElseThrow();
        for (int i = 0; i < 10; i++) {
            Long id = record(null, ParkingStatus.PAID, PaymentMethod.CASH, 40).getId();
            int events = jdbc.queryForObject("SELECT count(*) FROM sync_events WHERE type = 'RECORD_CANCELLED'", Integer.class);
            List<Throwable> out = race(
                    () -> parkingService.cancelRecord(id, "birinci gerekçe", admin),
                    () -> parkingService.cancelRecord(id, "ikinci gerekçe", admin));
            assertEquals(1, out.stream().filter(t -> t == null).count(), "one winner: " + out);
            Throwable loser = out.stream().filter(t -> t != null).findFirst().orElseThrow();
            assertEquals("ALREADY_CANCELLED", assertInstanceOf(ApiException.class, loser).getCode());
            assertEquals(1, jdbc.queryForObject("SELECT count(*) FROM audit_logs WHERE action = 'RECORD_CANCELLED' "
                    + "AND entity_id = ?", Integer.class, String.valueOf(id)));
            assertEquals(events + 1, jdbc.queryForObject(
                    "SELECT count(*) FROM sync_events WHERE type = 'RECORD_CANCELLED'", Integer.class));
        }
    }

    @Test
    void doubleLoginLeavesOneOpenShift() throws Exception {
        for (int i = 0; i < 10; i++) {
            User sameDevice = officer();
            assertEquals(java.util.Arrays.asList(null, null), race(
                    () -> shiftService.openShift(sameDevice, "dev-A"), () -> shiftService.openShift(sameDevice, "dev-A")));
            assertEquals(1, shifts(sameDevice, ""), "a double tap reuses the shift");

            User twoDevices = officer();
            assertEquals(java.util.Arrays.asList(null, null), race(
                    () -> shiftService.openShift(twoDevices, "dev-A"), () -> shiftService.openShift(twoDevices, "dev-B")));
            assertEquals(1, shifts(twoDevices, " AND end_time IS NULL"), "the later device closes the earlier one");
        }
    }

    private int shifts(User u, String extra) {
        return jdbc.queryForObject("SELECT count(*) FROM shifts WHERE user_id = ?" + extra, Integer.class, u.getId());
    }

    @Test
    void aStatementWithoutAnswerEndsAtTheSocketTimeoutAsUnavailable() {
        long t0 = System.nanoTime();
        RuntimeException ex = assertThrows(RuntimeException.class, () -> jdbc.execute("SELECT pg_sleep(" + SLOW_S + ")"));
        double seconds = (System.nanoTime() - t0) / 1e9;
        assertTrue(seconds >= SOCKET_TIMEOUT_S - 0.5 && seconds < SLOW_S, "gave up after " + seconds + " s");
        assertTrue(Overload.isDatabaseUnavailable(ex), "answered with 503: " + ex);
        assertEquals(1, jdbc.queryForObject("SELECT 1", Integer.class), "the pool replaced the dead connection");
    }

    @Test
    void aSlowMigrationIsNotCutOffByThePoolsSocketTimeout() throws Exception {
        var own = flyway.getConfiguration().getDataSource();
        assertFalse(own instanceof HikariDataSource, "Flyway has its own connection: " + own);
        try (var c = own.getConnection(); var st = c.createStatement()) {
            assertTrue(st.execute("SELECT pg_sleep(" + SLOW_S + ")"));
        }
    }

    @Test
    void aRealDeadlockIsRecognisedAsRetryable() throws Exception {
        Long a = officer().getId();
        Long b = officer().getId();
        CyclicBarrier bothHoldOne = new CyclicBarrier(2);
        List<Throwable> out = race(() -> lockBoth(a, b, bothHoldOne), () -> lockBoth(b, a, bothHoldOne));
        Throwable victim = out.stream().filter(t -> t != null).findFirst().orElseThrow();
        assertEquals(1, out.stream().filter(t -> t == null).count());
        assertTrue(Overload.isTransientConflict(victim), String.valueOf(victim));
        assertFalse(Overload.isDatabaseUnavailable(victim), String.valueOf(victim));
    }

    private Object lockBoth(Long first, Long second, CyclicBarrier bothHoldOne) {
        return new TransactionTemplate(txManager).execute(s -> {
            users.findByIdForUpdate(first);
            try {
                bothHoldOne.await();
            } catch (Exception e) {
                throw new IllegalStateException(e);
            }
            return users.findByIdForUpdate(second);
        });
    }

    @Test
    void aPlateDuplicateIsToldApartFromOtherViolations() {
        String insert = "INSERT INTO active_park_spots (id, current_plate, current_type, street, version) VALUES (?, ?, ?, 'TEVFIK_BEY', 0)";
        jdbc.update(insert, 900001, "34PK1001", "SMALL");
        assertTrue(IntegrityViolations.isDuplicateValue(violation(insert, 900002, "34PK1001", "SMALL")));
        Throwable samePrimaryKey = violation(insert, 900001, "34PK1002", "SMALL");
        assertTrue(IntegrityViolations.isDuplicate(samePrimaryKey));
        assertFalse(IntegrityViolations.isDuplicateValue(samePrimaryKey));
        assertFalse(IntegrityViolations.isDuplicate(violation(insert, 900003, "34PK1003", "YOK"))); // unknown type: FK
        assertTrue(IntegrityViolations.isMissingOrInvalidColumn(violation(insert, 900004, null, "SMALL")));
        jdbc.update("DELETE FROM active_park_spots WHERE id = 900001");
    }

    private Throwable violation(String sql, Object... args) {
        return assertThrows(org.springframework.dao.DataIntegrityViolationException.class, () -> jdbc.update(sql, args));
    }

    @Test
    void summaryQueriesRunOnPostgres() {
        User me = officer();
        record(me, ParkingStatus.PAID, PaymentMethod.CASH, 10.1);
        record(me, ParkingStatus.PAID, PaymentMethod.CASH, 10.2);
        record(me, ParkingStatus.PAID, null, 5);
        record(me, ParkingStatus.CANCELLED, PaymentMethod.CASH, 100);
        double debt = summaries.openRunaways(0, 1).totalDebt();
        record(me, ParkingStatus.RUNAWAY, null, 30.4);

        RecordSummaryService.DaySummary s = summaries.today(me.getUsername());
        assertEquals(20.3, s.cash());
        assertEquals(25.3, s.collected());
        assertEquals(3, s.paidCount());
        assertEquals(30.4, s.runawayAmount());
        RecordSummaryService.OpenRunaways open = summaries.openRunaways(0, 1);
        assertEquals(debt + 30.4, open.totalDebt(), 0.0001);
        assertEquals(1, open.content().size());

        users.updateLastLoginTime(me.getId(), LocalDateTime.now());
        assertNotNull(users.findById(me.getId()).orElseThrow().getLastLoginTime());
        users.updateLastLoginTime(me.getId(), null);
        assertNull(users.findById(me.getId()).orElseThrow().getLastLoginTime());
    }
}

package com.bilpark.backend.postgres;

import com.bilpark.backend.model.ParkingRecord;
import com.bilpark.backend.model.ParkingStatus;
import com.bilpark.backend.model.StreetLocation;
import com.bilpark.backend.report.ReportQueryRepository;
import com.bilpark.backend.repository.CheckInRequestRepository;
import com.bilpark.backend.repository.ParkSpotRepository;
import com.bilpark.backend.repository.ParkingRecordRepository;
import com.bilpark.backend.repository.ShiftRepository;
import com.bilpark.backend.service.RecordSummaryService;
import com.bilpark.backend.sql.OldIncome;
import com.bilpark.backend.sql.SqlRecorder;
import jakarta.persistence.EntityManager;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.MethodOrderer;
import org.junit.jupiter.api.Order;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.TestMethodOrder;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.context.annotation.Import;
import org.springframework.dao.DataIntegrityViolationException;
import org.springframework.data.domain.PageRequest;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;
import org.testcontainers.junit.jupiter.Container;
import org.testcontainers.junit.jupiter.Testcontainers;
import org.testcontainers.postgresql.PostgreSQLContainer;

import java.nio.charset.StandardCharsets;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.Statement;
import java.time.LocalDate;
import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.atomic.AtomicBoolean;

import static org.junit.jupiter.api.Assertions.*;

/**
 * V12 on a year of records (~260 thousand): the application's own SQL is explained without and with the three
 * indexes, and the migration is timed while check-outs go on. The plans are printed ("PLAN |") for the CI log.
 */
@SpringBootTest
@ActiveProfiles("test")
@Testcontainers(disabledWithoutDocker = true)
@Import(SqlRecorder.Config.class)
@TestMethodOrder(MethodOrderer.OrderAnnotation.class)
class HotQueryPlanPostgresTest {

    private static final int DAYS = 365;
    private static final int PER_ZONE_AND_DAY = 119; // x 6 zones x 365 days = 260 610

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

    @Autowired ParkingRecordRepository records;
    @Autowired ReportQueryRepository reports;
    @Autowired ParkSpotRepository spots;
    @Autowired ShiftRepository shifts;
    @Autowired CheckInRequestRepository requests;
    @Autowired RecordSummaryService summaries;
    @Autowired JdbcTemplate jdbc;
    @Autowired EntityManager em;
    @Autowired PlatformTransactionManager txManager;

    /** The database as it is before the deploy (V11) with a year of data; the application then starts and runs V12. */
    @BeforeAll
    static void aYearOfRecordsAtV11() throws Exception {
        String url = postgres.getJdbcUrl(), user = postgres.getUsername(), pass = postgres.getPassword();
        assertTrue(AppFlyway.forUrl(url, user, pass, "11").migrate().success);
        try (Connection c = DriverManager.getConnection(url, user, pass); Statement st = c.createStatement()) {
            st.execute("SET TIME ZONE 'Europe/Istanbul'");
            st.execute("SELECT setseed(0.17)");
            st.execute("INSERT INTO users (username, password, role, zone_id) "
                    + "SELECT 'plan' || i, 'x', 'OFFICER', (SELECT id FROM zones ORDER BY id OFFSET (i - 1) % 6 LIMIT 1) "
                    + "FROM generate_series(1, 12) i");
            // Written at check-out, so the rows lie on disk in exit order. 3 % runaways (half still open), 2 % cancelled.
            st.execute("""
                    INSERT INTO parking_records (license_plate, street, zone_id, region, neighborhood, entry_time,
                            exit_time, vehicle_type, fee, status, debt_paid, payment_method, collected_by_id,
                            collected_by_username, device_id, paid_minutes, cancelled_at)
                    SELECT plate, street, zone_id, 'Merkez', 'Bilecik', t, t + dur * interval '1 minute',
                           CASE WHEN r2 < 0.85 THEN 'SMALL' ELSE 'LARGE' END,
                           CASE WHEN dur <= 5 THEN 0 ELSE 25 + ceil(dur / 60.0) * 15.35 END,
                           CASE WHEN r < 0.03 THEN 'RUNAWAY' WHEN r < 0.05 THEN 'CANCELLED' ELSE 'PAID' END,
                           NOT (r < 0.015), CASE WHEN r < 0.03 THEN NULL WHEN r < 0.6 THEN 'CASH' ELSE 'POS' END,
                           uid, 'plan', 'dev-' || uid, GREATEST(dur - 5, 0),
                           CASE WHEN r >= 0.03 AND r < 0.05 THEN t + dur * interval '1 minute' END
                      FROM (SELECT z.id AS zone_id, z.street,
                                   LEAST(date_trunc('day', now()::timestamp) - d * interval '1 day' + interval '8 hours'
                                         + random() * interval '13 hours', now()::timestamp - interval '4 hours') AS t,
                                   (3 + random() * 200)::int AS dur, random() AS r, random() AS r2,
                                   lpad((1 + (random() * 80)::int)::text, 2, '0') || chr(65 + (random() * 25)::int)
                                       || chr(65 + (random() * 25)::int) || (100 + (random() * 899)::int) AS plate,
                                   (SELECT min(id) FROM users WHERE username LIKE 'plan%%') + (random() * 11)::int AS uid
                              FROM zones z, generate_series(0, %d) d, generate_series(1, %d) n) x
                     ORDER BY t + dur * interval '1 minute'
                    """.formatted(DAYS - 1, PER_ZONE_AND_DAY));
            st.execute("INSERT INTO shifts (user_id, username, zone_id, device_id, start_time, auto_closed) "
                    + "SELECT id, username, zone_id, 'dev-' || id, date_trunc('day', now()::timestamp), false "
                    + "FROM users WHERE username LIKE 'plan%'");
            st.execute("INSERT INTO active_park_spots (current_plate, street, zone_id, version, entry_time, current_type, status) "
                    + "SELECT '99AK' || (1000 + n), z.street, z.id, 0, now()::timestamp, 'SMALL', 'ACTIVE' "
                    + "FROM zones z, generate_series(z.id * 100, z.id * 100 + 30) n");
            st.execute("VACUUM ANALYZE");
        }
    }

    private Map<String, SqlRecorder.Work> hotQueries() {
        LocalDateTime now = LocalDateTime.now();
        LocalDateTime today = LocalDate.now().atStartOfDay();
        LocalDateTime month = LocalDate.now().minusDays(40).withDayOfMonth(1).atStartOfDay();
        Map<String, SqlRecorder.Work> q = new LinkedHashMap<>();
        q.put("history (street)", () -> records.findTop50ByStreetOrderByEntryTimeDesc(StreetLocation.TEVFIK_BEY));
        q.put("history (street, RUNAWAY)", () -> records.findTop200ByStreetAndStatusOrderByEntryTimeDesc(
                StreetLocation.CUMHURIYET, ParkingStatus.RUNAWAY));
        q.put("last 100 records", () -> records.findTop100ByOrderByEntryTimeDesc());
        q.put("records of one day", () -> records.findByEntryTimeRange(today.minusDays(3), today.minusDays(2)));
        q.put("plate search, few matches", () -> records.findTop200ByLicensePlateContainingOrderByEntryTimeDesc("34AB12"));
        q.put("plate search, no match", () -> records.findTop200ByLicensePlateContainingOrderByEntryTimeDesc("QQQQ"));
        q.put("plate search, many matches", () -> records.findTop200ByLicensePlateContainingOrderByEntryTimeDesc("34"));
        q.put("income summary (year)", () -> summaries.incomeSummary(now, null, null));
        q.put("income summary (one month selected)", () -> summaries.incomeSummary(now, month, month.plusMonths(1)));
        q.put("income by vehicle type", () -> records.sumPaidIncomeByVehicleType());
        q.put("count by status", () -> records.countByStatus());
        q.put("revenue of open shifts", () -> summaries.revenueByShift(shifts.findByEndTimeIsNullOrderByStartTimeAsc(), now));
        q.put("my summary today", () -> summaries.today("plan3"));
        q.put("open runaways (total, page)", () -> summaries.openRunaways(0, 50));
        q.put("open debt of parked plates", () -> records.sumUnpaidRunawayDebtByPlate(
                spots.findAll().stream().map(s -> s.getCurrentPlate()).toList()));
        q.put("personnel report (month)", () -> reports.personnelRecords(month, month.plusMonths(1)));
        q.put("period report (month, PAID)", () -> reports.byStatusAndExit(ParkingStatus.PAID, month, month.plusMonths(1)));
        q.put("records report (count by entry, month)", () -> reports.countByEntry(month, month.plusMonths(1)));
        return q;
    }

    /** EXPLAIN ANALYZE of every parking_records statement each entry sends, with the values it sent. */
    private Map<String, String> plans(String label) throws Exception {
        Map<String, String> out = new LinkedHashMap<>();
        for (Map.Entry<String, SqlRecorder.Work> e : hotQueries().entrySet()) {
            StringBuilder text = new StringBuilder();
            double ms = 0;
            for (SqlRecorder.Stmt s : SqlRecorder.record(e.getValue()).statements()) {
                if (!s.sql().contains("parking_records")) continue;
                explain(s); // warm the cache: both sides are measured from memory
                String plan = explain(s);
                ms += Double.parseDouble(plan.replaceAll("(?s).*Execution Time: ([0-9.]+) ms.*", "$1"));
                text.append(plan);
            }
            assertFalse(text.isEmpty(), e.getKey());
            System.out.printf("PLANTIME | %s | %s | %.1f ms%n", label, e.getKey(), ms);
            text.toString().lines().forEach(l -> System.out.println("PLAN | " + label + " | " + e.getKey() + " | " + l));
            out.put(e.getKey(), text.toString());
        }
        return out;
    }

    private String explain(SqlRecorder.Stmt s) {
        return jdbc.execute((Connection c) -> {
            try (PreparedStatement ps = c.prepareStatement("EXPLAIN (ANALYZE, BUFFERS) " + s.sql())) {
                for (Map.Entry<Integer, Object> p : s.params().entrySet()) ps.setObject(p.getKey(), p.getValue());
                StringBuilder sb = new StringBuilder();
                try (ResultSet rs = ps.executeQuery()) {
                    while (rs.next()) sb.append(rs.getString(1)).append('\n');
                }
                return sb.toString();
            }
        });
    }

    private static String v12() throws Exception {
        try (var in = HotQueryPlanPostgresTest.class.getResourceAsStream("/db/migration/V12__parking_record_indexes.sql")) {
            return new String(in.readAllBytes(), StandardCharsets.UTF_8);
        }
    }

    private int indexes() {
        return jdbc.queryForObject("SELECT count(*) FROM pg_indexes WHERE tablename = 'parking_records' AND indexname IN "
                + "('ix_parking_records_entry_time', 'ix_parking_records_street_entry', 'ix_parking_records_status_exit')",
                Integer.class);
    }

    @Test
    @Order(1)
    void theApplicationBuiltTheIndexesAtStartWithoutTouchingARow() {
        Map<String, Object> run = jdbc.queryForMap(
                "SELECT success, execution_time FROM flyway_schema_history WHERE version = '12'");
        assertEquals(true, run.get("success"));
        long rows = records.count();
        assertEquals((long) 6 * DAYS * PER_ZONE_AND_DAY, rows);
        assertEquals(3, indexes());
        // nothing that was there before is dropped
        assertEquals(6, jdbc.queryForObject("SELECT count(*) FROM pg_indexes WHERE tablename = 'parking_records' AND "
                + "indexname IN ('ix_parking_records_exit_time', 'ix_parking_records_license_plate', 'ix_parking_records_status', "
                + "'ix_parking_records_cancelled_at', 'ix_parking_records_collected_by') OR indexname = 'parking_records_pkey'",
                Integer.class));
        System.out.println("V12 | flyway at start: " + run.get("execution_time") + " ms on " + rows + " rows");
        for (Map<String, Object> m : jdbc.queryForList("SELECT indexrelname AS name, pg_size_pretty(pg_relation_size(indexrelid)) "
                + "AS size FROM pg_stat_user_indexes WHERE relname = 'parking_records' ORDER BY 1")) {
            System.out.println("V12 | index " + m.get("name") + " " + m.get("size"));
        }
    }

    @Test
    @Order(2)
    void plansWithoutAndWithTheIndexes() throws Exception {
        jdbc.execute("DROP INDEX ix_parking_records_entry_time, ix_parking_records_street_entry, ix_parking_records_status_exit");
        Map<String, String> before = plans("before");
        new TransactionTemplate(txManager).executeWithoutResult(t -> {
            try {
                jdbc.execute(v12());
                jdbc.execute(v12()); // a second run changes nothing
            } catch (Exception e) {
                throw new IllegalStateException(e);
            }
        });
        assertEquals(3, indexes());
        Map<String, String> after = plans("after");

        for (String name : List.of("history (street)", "last 100 records", "records of one day",
                "income summary (one month selected)", "revenue of open shifts", "my summary today")) {
            assertFalse(after.get(name).contains("Seq Scan on parking_records"), name + "\n" + after.get(name));
        }
        for (String name : List.of("history (street)", "last 100 records")) {
            assertTrue(before.get(name).contains("Seq Scan on parking_records"), name + "\n" + before.get(name));
        }
    }

    /** What a deploy does to the field: the old version keeps checking cars out while the new one builds the indexes. */
    @Test
    @Order(3)
    void writesWaitForTheBuildAndReadsDoNot() throws Exception {
        jdbc.execute("DROP INDEX ix_parking_records_entry_time, ix_parking_records_street_entry, ix_parking_records_status_exit");
        AtomicBoolean done = new AtomicBoolean();
        List<Throwable> errors = java.util.Collections.synchronizedList(new ArrayList<>());
        long[] worst = new long[2]; // ms: write, read
        int[] n = new int[2];
        List<Runnable> work = List.of(
                () -> {
                    ParkingRecord r = new ParkingRecord("34GC1234", StreetLocation.CUMHURIYET, null, "Merkez", "Bilecik",
                            LocalDateTime.now().minusHours(1));
                    r.setExitTime(LocalDateTime.now());
                    r.setStatus(ParkingStatus.CANCELLED);
                    records.save(r);
                },
                () -> jdbc.queryForObject("SELECT count(*) FROM parking_records WHERE license_plate = '34GC1234'", Integer.class));
        List<Thread> threads = new ArrayList<>();
        for (int i = 0; i < 2; i++) {
            int k = i;
            Thread t = new Thread(() -> {
                try {
                    while (!done.get()) {
                        long t0 = System.nanoTime();
                        work.get(k).run();
                        worst[k] = Math.max(worst[k], (System.nanoTime() - t0) / 1_000_000);
                        n[k]++;
                    }
                } catch (Throwable e) {
                    errors.add(e);
                }
            });
            t.start();
            threads.add(t);
        }
        long t0 = System.nanoTime();
        try (Connection c = DriverManager.getConnection(postgres.getJdbcUrl(), postgres.getUsername(), postgres.getPassword());
             Statement st = c.createStatement()) {
            c.setAutoCommit(false); // Flyway runs the file in one transaction
            st.execute(v12());
            c.commit();
        } finally {
            done.set(true);
        }
        long build = (System.nanoTime() - t0) / 1_000_000;
        for (Thread t : threads) t.join(60_000);
        System.out.println("V12 | build " + build + " ms; slowest write meanwhile " + worst[0] + " ms (" + n[0]
                + " writes), slowest read " + worst[1] + " ms (" + n[1] + " reads)");
        assertEquals(List.of(), errors);
        assertEquals(3, indexes());
        assertTrue(n[0] > 0 && n[1] > 0);
        assertTrue(build < 30_000, "far below the 60 s socket timeout of a waiting check-out: " + build + " ms");
    }

    @Test
    @Order(4)
    void combinedIncomeQueriesEqualTheOldOnesOnAYearOfRecords() {
        LocalDateTime now = LocalDateTime.now();
        LocalDate today = now.toLocalDate();
        List<LocalDate[]> periods = new ArrayList<>();
        periods.add(null);
        periods.add(new LocalDate[]{LocalDate.of(today.getYear() - 1, 11, 1), LocalDate.of(today.getYear(), 10, 31)});
        periods.add(new LocalDate[]{today.minusDays(3), today});
        for (LocalDate[] p : periods) {
            LocalDateTime from = p == null ? null : p[0].atStartOfDay();
            LocalDateTime to = p == null ? null : p[1].plusDays(1).atStartOfDay();
            Map<String, Double> actual = summaries.incomeSummary(now, from, to);
            OldIncome.summary(em, now, from, to).forEach((k, v) ->
                    OldIncome.assertSameMoney(v, actual.get(k), k + " " + from + " - " + to));
            assertTrue(actual.get("yearly") > 0);
        }
        var open = shifts.findByEndTimeIsNullOrderByStartTimeAsc();
        Map<Long, Double> revenue = summaries.revenueByShift(open, now);
        assertEquals(open.size(), revenue.size());
        open.forEach(s -> OldIncome.assertSameMoney(OldIncome.shift(em, s, now), revenue.get(s.getId()), "shift " + s.getId()));
    }

    /** The insert no longer looks first, so the primary key alone must stop a second row with the same id. */
    @Test
    @Order(5)
    void aSecondCheckInRequestWithTheSameIdIsRejectedByTheKey() {
        TransactionTemplate tx = new TransactionTemplate(txManager);
        String id = UUID.randomUUID().toString();
        tx.executeWithoutResult(s -> requests.insert(id, "34AA1", 1L, LocalDateTime.now()));
        assertThrows(DataIntegrityViolationException.class,
                () -> tx.executeWithoutResult(s -> requests.insert(id, "34AA2", 2L, LocalDateTime.now())));
        assertEquals("34AA1", requests.findById(id).orElseThrow().getPlate());
        requests.deleteById(id);
        assertTrue(requests.findById(id).isEmpty(), "delete still deletes");
    }
}

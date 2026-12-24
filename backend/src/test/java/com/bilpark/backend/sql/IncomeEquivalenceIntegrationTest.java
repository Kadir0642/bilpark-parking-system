package com.bilpark.backend.sql;

import com.bilpark.backend.model.ParkingRecord;
import com.bilpark.backend.model.ParkingStatus;
import com.bilpark.backend.model.Role;
import com.bilpark.backend.model.Shift;
import com.bilpark.backend.model.StreetLocation;
import com.bilpark.backend.model.User;
import com.bilpark.backend.service.RecordSummaryService;
import jakarta.persistence.EntityManager;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.transaction.annotation.Transactional;

import java.time.LocalDate;
import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Random;

import static org.junit.jupiter.api.Assertions.*;

/**
 * The combined income queries give the same money as the old one-query-per-number code ({@link OldIncome}) on seeded
 * random records packed around every boundary. Rolled back after each test.
 */
@SpringBootTest
@ActiveProfiles("test")
@Transactional
class IncomeEquivalenceIntegrationTest {

    @Autowired EntityManager em;
    @Autowired RecordSummaryService summaries;

    /** Moments where day, week, month and year borders fall together or cross each other. */
    private static final List<LocalDateTime> NOWS = List.of(
            LocalDateTime.of(2031, 1, 1, 0, 0),                      // first moment of a year
            LocalDateTime.of(2031, 1, 3, 10, 15, 30),                // the last 7 days start in the old year
            LocalDateTime.of(2031, 3, 1, 0, 0, 1),                   // the last 7 days start in the month before
            LocalDateTime.of(2032, 2, 29, 23, 59, 59, 999_999_000),  // leap day, last microsecond
            LocalDateTime.of(2031, 12, 24, 14, 0),
            LocalDateTime.of(2031, 12, 31, 23, 59, 59));

    private static List<LocalDate[]> periods(LocalDate today) {
        int y = today.getYear();
        List<LocalDate[]> p = new ArrayList<>();
        p.add(null);                                                                    // no period selected
        p.add(new LocalDate[]{LocalDate.of(y, 1, 1), LocalDate.of(y, 12, 31)});         // fiscal year = calendar year
        p.add(new LocalDate[]{LocalDate.of(y - 1, 1, 1), LocalDate.of(y - 1, 12, 31)}); // the year before
        p.add(new LocalDate[]{LocalDate.of(y - 1, 11, 1), LocalDate.of(y, 10, 31)});    // fiscal year from November
        p.add(new LocalDate[]{today, today});                                           // only today
        p.add(new LocalDate[]{today.minusDays(3), today.plusDays(3)});                  // starts inside the week
        p.add(new LocalDate[]{today.minusDays(20), today.minusDays(1)});                // ends yesterday
        p.add(new LocalDate[]{today.plusDays(1), today.plusDays(30)});                  // future
        p.add(new LocalDate[]{today, today.minusDays(10)});                             // end before start
        return p;
    }

    private static double fee(Random rnd) {
        return rnd.nextInt(30_000) / 100.0;
    }

    private ParkingRecord record(Random rnd, LocalDateTime exit) {
        ParkingRecord r = new ParkingRecord("34EQ" + (1000 + rnd.nextInt(9000)), StreetLocation.CUMHURIYET, null,
                "Merkez", "Bilecik", exit == null ? null : exit.minusMinutes(rnd.nextInt(300)));
        r.setExitTime(exit);
        int s = rnd.nextInt(10);
        r.setStatus(s < 6 ? ParkingStatus.PAID : s < 8 ? ParkingStatus.RUNAWAY : ParkingStatus.CANCELLED);
        r.setDebtPaid(r.getStatus() != ParkingStatus.RUNAWAY || rnd.nextBoolean());
        r.setFee(rnd.nextInt(25) == 0 ? null : fee(rnd));
        return r;
    }

    @Test
    void incomeSummaryMatchesTheOldCalculation() {
        Random rnd = new Random(20261224);
        int compared = 0, notZero = 0;
        for (LocalDateTime now : NOWS) {
            LocalDate today = now.toLocalDate();
            List<LocalDateTime> borders = new ArrayList<>(List.of(now, now.minusDays(7), today.atStartOfDay(),
                    today.plusDays(1).atStartOfDay(), today.withDayOfMonth(1).atStartOfDay(),
                    today.withDayOfYear(1).atStartOfDay()));
            for (LocalDate[] p : periods(today)) {
                if (p != null) borders.addAll(List.of(p[0].atStartOfDay(), p[1].plusDays(1).atStartOfDay()));
            }
            for (LocalDateTime b : borders) {
                for (long micros : new long[]{-1_000_000, -1, 0, 1, 1_000_000}) {
                    em.persist(record(rnd, b.plusNanos(micros * 1000)));
                    em.persist(record(rnd, b.plusNanos(micros * 1000)));
                }
            }
            for (int i = 0; i < 300; i++) em.persist(record(rnd, now.minusMinutes(rnd.nextInt(800 * 24 * 60))));
            em.persist(record(rnd, null));
            em.flush();

            for (LocalDate[] p : periods(today)) {
                LocalDateTime from = p == null ? null : p[0].atStartOfDay();
                LocalDateTime to = p == null ? null : p[1].plusDays(1).atStartOfDay();
                Map<String, Double> expected = OldIncome.summary(em, now, from, to);
                Map<String, Double> actual = summaries.incomeSummary(now, from, to);
                assertEquals(expected.keySet(), actual.keySet());
                for (String k : expected.keySet()) {
                    OldIncome.assertSameMoney(expected.get(k), actual.get(k), k + " at " + now + " for " + from + " - " + to);
                    compared++;
                    if (expected.get(k) > 0) notZero++;
                }
            }
        }
        assertEquals(NOWS.size() * 9 * 4, compared);
        assertTrue(notZero > compared / 2, "the data reaches the periods: " + notZero + " of " + compared);
    }

    @Test
    void shiftRevenueMatchesTheOldCalculation() {
        Random rnd = new Random(42);
        LocalDateTime now = LocalDateTime.of(2031, 12, 24, 14, 0);
        List<User> officers = new ArrayList<>();
        for (int i = 0; i < 4; i++) {
            User u = new User("eq_" + i + "_" + System.nanoTime(), "x", Role.OFFICER, null);
            em.persist(u);
            officers.add(u);
        }
        List<Shift> shifts = new ArrayList<>();
        for (User u : officers) {
            for (String device : List.of("eq-a", "eq-b")) { // the same device is used by several officers
                Shift s = new Shift(u, null, device, now.minusMinutes(rnd.nextInt(600)));
                em.persist(s);
                shifts.add(s);
            }
        }
        Shift yesterday = new Shift(officers.get(0), null, "eq-a", now.minusDays(1)); // overlaps the officer's other shift
        Shift idle = new Shift(officers.get(1), null, "eq-never-used", now.minusHours(1));
        Shift closedMeanwhile = new Shift(officers.get(2), null, "eq-b", now.minusHours(5));
        closedMeanwhile.setEndTime(now.minusHours(1));
        for (Shift s : List.of(yesterday, idle, closedMeanwhile)) {
            em.persist(s);
            shifts.add(s);
        }
        List<LocalDateTime> borders = new ArrayList<>(List.of(now, now.minusSeconds(1)));
        for (Shift s : shifts) borders.addAll(List.of(s.getStartTime(), s.getStartTime().minusNanos(1000)));
        for (int i = 0; i < 1500; i++) {
            LocalDateTime exit = i % 3 == 0 ? borders.get(rnd.nextInt(borders.size())) : now.minusMinutes(rnd.nextInt(1800));
            ParkingRecord r = record(rnd, exit);
            r.setCollectedBy(rnd.nextInt(20) == 0 ? null : officers.get(rnd.nextInt(officers.size())));
            r.setDeviceId(rnd.nextInt(20) == 0 ? null : rnd.nextBoolean() ? "eq-a" : "eq-b");
            em.persist(r);
        }
        em.flush();

        Map<Long, Double> actual = summaries.revenueByShift(shifts, now);
        assertEquals(shifts.size(), actual.size());
        for (Shift s : shifts) {
            OldIncome.assertSameMoney(OldIncome.shift(em, s, now), actual.get(s.getId()), "shift " + s.getStartTime());
        }
        assertEquals(0.0, actual.get(idle.getId()));
        assertTrue(actual.get(closedMeanwhile.getId()) > 0, "a shift closed after the list was read keeps its revenue");
        assertEquals(Map.of(), summaries.revenueByShift(List.of(), now));
    }
}

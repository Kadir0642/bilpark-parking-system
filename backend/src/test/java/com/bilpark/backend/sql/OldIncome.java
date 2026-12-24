package com.bilpark.backend.sql;

import com.bilpark.backend.model.Shift;
import jakarta.persistence.EntityManager;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.time.LocalDateTime;
import java.util.Map;

import static org.junit.jupiter.api.Assertions.assertEquals;

/**
 * The income calculation as it was before V12 (one SUM per period, one SUM per shift), kept as the reference the
 * combined queries are compared with. Do not "improve" it.
 */
public final class OldIncome {

    private OldIncome() {}

    private static double range(EntityManager em, LocalDateTime start, LocalDateTime end) {
        return ((Number) em.createQuery("SELECT COALESCE(SUM(r.fee), 0) FROM ParkingRecord r "
                        + "WHERE r.status = com.bilpark.backend.model.ParkingStatus.PAID "
                        + "AND r.exitTime >= :start AND r.exitTime < :end")
                .setParameter("start", start).setParameter("end", end).getSingleResult()).doubleValue();
    }

    /** ParkingController.getIncomeSummary, with "now" as a parameter. */
    public static Map<String, Double> summary(EntityManager em, LocalDateTime now, LocalDateTime customStart,
                                              LocalDateTime customEnd) {
        // Daily
        LocalDateTime startOfDay = now.toLocalDate().atStartOfDay();
        LocalDateTime endOfDay = startOfDay.plusDays(1);
        if (customStart != null) {
            if (startOfDay.isBefore(customStart)) startOfDay = customStart;
            if (endOfDay.isAfter(customEnd)) endOfDay = customEnd;
        }
        double daily = startOfDay.isBefore(endOfDay) ? range(em, startOfDay, endOfDay) : 0.0;

        // Weekly
        LocalDateTime startOfWeek = now.minusDays(7);
        LocalDateTime endOfWeek = now;
        if (customStart != null) {
            if (startOfWeek.isBefore(customStart)) startOfWeek = customStart;
            if (endOfWeek.isAfter(customEnd)) endOfWeek = customEnd;
        }
        double weekly = startOfWeek.isBefore(endOfWeek) ? range(em, startOfWeek, endOfWeek) : 0.0;

        // Monthly
        LocalDateTime startOfMonth = now.toLocalDate().withDayOfMonth(1).atStartOfDay();
        LocalDateTime endOfMonth = now;
        if (customStart != null) {
            if (startOfMonth.isBefore(customStart)) startOfMonth = customStart;
            if (endOfMonth.isAfter(customEnd)) endOfMonth = customEnd;
        }
        double monthly = startOfMonth.isBefore(endOfMonth) ? range(em, startOfMonth, endOfMonth) : 0.0;

        // Yearly (Total in period if selected)
        LocalDateTime startOfYear = now.toLocalDate().withDayOfYear(1).atStartOfDay();
        LocalDateTime endOfYear = now;
        if (customStart != null) {
            startOfYear = customStart;
            endOfYear = customEnd;
        }
        double yearly = startOfYear.isBefore(endOfYear) ? range(em, startOfYear, endOfYear) : 0.0;

        return Map.of("daily", daily, "weekly", weekly, "monthly", monthly, "yearly", yearly);
    }

    /** ParkingRecordRepository.getIncomeByCollectorAndDevice for one shift. */
    public static double shift(EntityManager em, Shift s, LocalDateTime now) {
        return ((Number) em.createQuery("SELECT COALESCE(SUM(r.fee), 0) FROM ParkingRecord r "
                        + "WHERE r.status = com.bilpark.backend.model.ParkingStatus.PAID AND r.collectedBy = :user "
                        + "AND r.deviceId = :deviceId AND r.exitTime >= :start AND r.exitTime < :end")
                .setParameter("user", s.getUser()).setParameter("deviceId", s.getDeviceId())
                .setParameter("start", s.getStartTime()).setParameter("end", now)
                .getSingleResult()).doubleValue();
    }

    /**
     * Equal to the kuruş. Fees are double precision, so the last bits of a sum depend on the order the database adds
     * the rows in; that was so before too.
     */
    public static void assertSameMoney(double expected, double actual, String what) {
        assertEquals(kurus(expected), kurus(actual), what);
        assertEquals(expected, actual, 0.0001, what);
    }

    private static BigDecimal kurus(double v) {
        return BigDecimal.valueOf(v).setScale(2, RoundingMode.HALF_UP);
    }
}

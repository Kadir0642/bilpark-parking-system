package com.bilpark.backend.service;

import com.bilpark.backend.common.Paging;
import com.bilpark.backend.model.ParkingRecord;
import com.bilpark.backend.model.ParkingStatus;
import com.bilpark.backend.model.PaymentMethod;
import com.bilpark.backend.model.Shift;
import com.bilpark.backend.repository.ParkingRecordRepository;
import org.springframework.data.domain.PageRequest;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.time.Clock;
import java.time.LocalDate;
import java.time.LocalDateTime;
import java.time.temporal.ChronoUnit;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * Money totals the clients show, summed by the database over every matching record. A client must never add up a
 * list that has a row limit. Contract: docs/api-ozet-ve-hata.md.
 */
@Service
public class RecordSummaryService {

    /** GET /api/me/summary. */
    public record DaySummary(LocalDate date, LocalDateTime asOf, String username, double cash, double pos,
                             double collected, long paidCount, long subscriptionExits, long runawayCount,
                             double runawayAmount) {}

    /** GET /api/admin/runaways/open: the total and totalElements cover all open runaways, content is one page. */
    public record OpenRunaways(double totalDebt, List<ParkingRecord> content, int page, int size, long totalElements,
                               long totalPages) {}

    private final ParkingRecordRepository records;
    private final Clock clock;

    public RecordSummaryService(ParkingRecordRepository records, Clock clock) {
        this.records = records;
        this.clock = clock;
    }

    /** What this user closed today (exit time, Europe/Istanbul), on any device and in any zone. */
    @Transactional(readOnly = true)
    public DaySummary today(String username) {
        LocalDateTime now = LocalDateTime.now(clock).truncatedTo(ChronoUnit.SECONDS);
        LocalDate day = now.toLocalDate();
        double cash = 0, pos = 0, collected = 0, runawayAmount = 0;
        long paid = 0, subscription = 0, runaway = 0;
        for (Object[] row : records.sumByCollector(username, day.atStartOfDay(), day.plusDays(1).atStartOfDay())) {
            long count = ((Number) row[2]).longValue();
            double fee = ((Number) row[3]).doubleValue();
            if (row[0] == ParkingStatus.RUNAWAY) {
                runaway += count;
                runawayAmount += fee;
                continue;
            }
            paid += count;
            collected += fee;
            if (row[1] == PaymentMethod.CASH) cash += fee;
            else if (row[1] == PaymentMethod.POS) pos += fee;
            else if (row[1] == PaymentMethod.SUBSCRIPTION) subscription += count;
        }
        return new DaySummary(day, now, username, money(cash), money(pos), money(collected), paid, subscription,
                runaway, money(runawayAmount));
    }

    /** Unpaid runaway debt over all records, with one page of the newest ones. */
    @Transactional(readOnly = true)
    public OpenRunaways openRunaways(int page, int size) {
        PageRequest paging = Paging.of(page, size);
        Object[] total = records.sumOpenRunaways().get(0);
        long count = ((Number) total[0]).longValue();
        long pages = (count + paging.getPageSize() - 1) / paging.getPageSize();
        return new OpenRunaways(money(((Number) total[1]).doubleValue()), records.findOpenRunaways(paging),
                paging.getPageNumber(), paging.getPageSize(), count, pages);
    }

    /** Half-open time range; empty when from is not before to. */
    private record Span(LocalDateTime from, LocalDateTime to) {
        boolean isEmpty() {
            return !from.isBefore(to);
        }
    }

    /**
     * GET /api/parking/bi/income-summary: PAID income of today, the last 7 days, this month and this year, by exit
     * time, read in one pass. With a selected period (both ends given) the first three are cut to it and "yearly" is
     * the whole period. The week can start before the year does, so the read covers the union of the four.
     */
    public Map<String, Double> incomeSummary(LocalDateTime now, LocalDateTime periodStart, LocalDateTime periodEnd) {
        LocalDate today = now.toLocalDate();
        boolean selected = periodStart != null && periodEnd != null;
        List<Span> spans = new ArrayList<>(List.of(
                new Span(today.atStartOfDay(), today.plusDays(1).atStartOfDay()),
                new Span(now.minusDays(7), now),
                new Span(today.withDayOfMonth(1).atStartOfDay(), now)));
        if (selected) {
            spans.replaceAll(s -> new Span(
                    s.from().isBefore(periodStart) ? periodStart : s.from(),
                    s.to().isAfter(periodEnd) ? periodEnd : s.to()));
        }
        spans.add(selected ? new Span(periodStart, periodEnd) : new Span(today.withDayOfYear(1).atStartOfDay(), now));

        List<Span> filled = spans.stream().filter(s -> !s.isEmpty()).toList();
        Object[] sums = new Object[4];
        if (!filled.isEmpty()) {
            LocalDateTime from = filled.stream().map(Span::from).min(Comparator.naturalOrder()).orElseThrow();
            LocalDateTime to = filled.stream().map(Span::to).max(Comparator.naturalOrder()).orElseThrow();
            Span day = spans.get(0), week = spans.get(1), month = spans.get(2), year = spans.get(3);
            sums = records.sumPaidByPeriods(from, to, day.from(), day.to(), week.from(), week.to(),
                    month.from(), month.to(), year.from(), year.to()).get(0);
        }
        return Map.of("daily", amount(sums[0]), "weekly", amount(sums[1]),
                "monthly", amount(sums[2]), "yearly", amount(sums[3]));
    }

    /** What each shift collected so far (PAID, same officer and device, from the shift's start until now), by shift id. */
    public Map<Long, Double> revenueByShift(List<Shift> shifts, LocalDateTime now) {
        Map<Long, Double> out = new HashMap<>();
        if (shifts.isEmpty()) return out;
        for (Shift s : shifts) out.put(s.getId(), 0.0);
        for (Object[] row : records.sumPaidByShift(out.keySet(), now)) out.put((Long) row[0], amount(row[1]));
        return out;
    }

    private static double amount(Object sum) {
        return sum == null ? 0.0 : ((Number) sum).doubleValue();
    }

    /** Fees are stored as double precision: rounding to kuruş removes the summing error (1650.0000000000002). */
    private static double money(double v) {
        return BigDecimal.valueOf(v).setScale(2, RoundingMode.HALF_UP).doubleValue();
    }
}

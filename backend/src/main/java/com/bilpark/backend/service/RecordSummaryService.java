package com.bilpark.backend.service;

import com.bilpark.backend.common.Paging;
import com.bilpark.backend.model.ParkingRecord;
import com.bilpark.backend.model.ParkingStatus;
import com.bilpark.backend.model.PaymentMethod;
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
import java.util.List;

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

    /** Fees are stored as double precision: rounding to kuruş removes the summing error (1650.0000000000002). */
    private static double money(double v) {
        return BigDecimal.valueOf(v).setScale(2, RoundingMode.HALF_UP).doubleValue();
    }
}

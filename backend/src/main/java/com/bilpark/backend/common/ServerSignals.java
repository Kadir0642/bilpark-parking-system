package com.bilpark.backend.common;

import org.springframework.stereotype.Component;
import org.springframework.transaction.TransactionExecution;
import org.springframework.transaction.TransactionExecutionListener;

import java.time.Clock;
import java.time.Instant;

/**
 * What the process already knows about its own state, for GET /api/health: the outcome of the last database
 * transaction and the number of recent 5xx answers. Memory only; reading it never touches the database.
 * Spring Boot registers it with the transaction manager because it is a TransactionExecutionListener bean.
 */
@Component
public class ServerSignals implements TransactionExecutionListener {

    /** ok = the last transaction reached the database. */
    public record DbOutcome(boolean ok, Instant at) {}

    static final int WINDOW_MINUTES = 5;

    private final Clock clock;
    private volatile DbOutcome lastDb;
    private final long[] minute = new long[WINDOW_MINUTES]; // which minute the slot counts
    private final int[] count = new int[WINDOW_MINUTES];

    public ServerSignals(Clock clock) {
        this.clock = clock;
    }

    /** null until the first transaction. */
    public DbOutcome lastDb() {
        return lastDb;
    }

    @Override
    public void afterBegin(TransactionExecution tx, Throwable failure) {
        if (failure != null) failed(failure);
    }

    @Override
    public void afterCommit(TransactionExecution tx, Throwable failure) {
        if (failure == null) lastDb = new DbOutcome(true, clock.instant());
        else failed(failure);
    }

    @Override
    public void afterRollback(TransactionExecution tx, Throwable failure) {
        if (failure != null) failed(failure);
    }

    private void failed(Throwable failure) {
        if (Overload.isDatabaseUnavailable(failure)) lastDb = new DbOutcome(false, clock.instant());
    }

    public synchronized void serverError() {
        long now = clock.millis() / 60_000;
        int slot = (int) (now % WINDOW_MINUTES);
        if (minute[slot] != now) {
            minute[slot] = now;
            count[slot] = 0;
        }
        count[slot]++;
    }

    /** 5xx answers in the last 5 minutes (whole minutes, the current one included). */
    public synchronized int recentServerErrors() {
        long now = clock.millis() / 60_000;
        int sum = 0;
        for (int i = 0; i < WINDOW_MINUTES; i++) {
            if (now - minute[i] < WINDOW_MINUTES) sum += count[i];
        }
        return sum;
    }
}

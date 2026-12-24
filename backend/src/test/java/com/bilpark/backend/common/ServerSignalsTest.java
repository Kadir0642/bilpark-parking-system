package com.bilpark.backend.common;

import org.junit.jupiter.api.Test;

import java.sql.SQLException;
import java.time.Clock;
import java.time.Instant;
import java.time.ZoneId;
import java.time.ZoneOffset;

import static org.junit.jupiter.api.Assertions.*;

class ServerSignalsTest {

    private Instant now = Instant.parse("2026-12-23T10:00:30Z");
    private final ServerSignals signals = new ServerSignals(new Clock() {
        @Override public ZoneId getZone() { return ZoneOffset.UTC; }
        @Override public Clock withZone(ZoneId z) { return this; }
        @Override public Instant instant() { return now; }
    });

    @Test
    void lastDatabaseOutcome() {
        assertNull(signals.lastDb());
        signals.afterCommit(null, null);
        assertTrue(signals.lastDb().ok());
        now = now.plusSeconds(5);
        signals.afterBegin(null, new RuntimeException(new SQLException("refused", "08001")));
        assertFalse(signals.lastDb().ok());
        assertEquals(now, signals.lastDb().at());
        signals.afterBegin(null, null); // begun, outcome not known yet
        assertFalse(signals.lastDb().ok());
        signals.afterCommit(null, null);
        signals.afterCommit(null, new RuntimeException(new SQLException("duplicate", "23505"))); // the database answered
        assertTrue(signals.lastDb().ok());
    }

    @Test
    void serverErrorsAreForgottenAfterFiveMinutes() {
        signals.serverError();
        signals.serverError();
        now = now.plusSeconds(120);
        signals.serverError();
        assertEquals(3, signals.recentServerErrors());
        now = now.plusSeconds(180);
        assertEquals(1, signals.recentServerErrors());
        now = now.plusSeconds(3600);
        assertEquals(0, signals.recentServerErrors());
        signals.serverError();
        assertEquals(1, signals.recentServerErrors());
    }
}

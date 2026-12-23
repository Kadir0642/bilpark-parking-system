package com.bilpark.backend.sync;

import com.bilpark.backend.common.ErrorCodes;
import com.bilpark.backend.common.Overload;
import com.bilpark.backend.common.RetryLaterException;
import com.bilpark.backend.model.SyncEvent;
import org.springframework.http.HttpStatus;
import org.springframework.jdbc.core.ConnectionCallback;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.SQLException;
import java.util.Collections;
import java.util.List;

/**
 * Appends the events of one transaction to sync_events so that ids follow commit order: a transaction-level advisory
 * lock is taken before the ids are drawn and PostgreSQL releases it when the commit is done. Whoever sees id N will
 * therefore never see a smaller id appear later.
 *
 * Must be the last database work of the transaction: no row lock is requested while this lock is held, so it cannot
 * take part in a deadlock, and it is held only for the insert and the commit. Lock and insert travel in one round
 * trip (two statements in one request), so ordering costs a write no extra round trip.
 */
@Component
class EventLogWriter {

    /** Any constant works; every writer of sync_events must use the same one ("BILPARK" in ASCII). */
    static final long LOCK_KEY = 0x42494C5041524BL;

    /**
     * Both limits are transaction-local. idle_in_transaction ends the session of an application that disappeared
     * between insert and commit, which frees the lock before the waiting writers give up (lock_timeout).
     */
    static final String LOCK_SQL = "SELECT set_config('lock_timeout', '15s', true), "
            + "set_config('idle_in_transaction_session_timeout', '10s', true); "
            + "SELECT pg_advisory_xact_lock(" + LOCK_KEY + "); ";

    private static final String INSERT_SQL =
            "INSERT INTO sync_events (type, scope, zone_id, street, target_user_id, payload, created_at) VALUES ";
    private static final String LOCK_NOT_AVAILABLE = "55P03";

    private final JdbcTemplate jdbc;

    EventLogWriter(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    /** Runs on the connection of the current transaction. Rows get increasing ids in list order. */
    void append(List<SyncEvent> events) {
        if (events.isEmpty()) return;
        jdbc.execute((ConnectionCallback<Void>) con -> {
            String sql = lockSql(con) + INSERT_SQL
                    + String.join(", ", Collections.nCopies(events.size(), "(?, ?, ?, ?, ?, ?, ?)"));
            try (PreparedStatement ps = con.prepareStatement(sql)) {
                int i = 1;
                for (SyncEvent e : events) {
                    ps.setString(i++, e.getType().name());
                    ps.setString(i++, e.getScope().name());
                    ps.setObject(i++, e.getZoneId(), java.sql.Types.BIGINT);
                    ps.setString(i++, e.getStreet());
                    ps.setObject(i++, e.getTargetUserId(), java.sql.Types.BIGINT);
                    ps.setString(i++, e.getPayload());
                    ps.setObject(i++, e.getCreatedAt());
                }
                ps.execute();
            } catch (SQLException ex) {
                if (LOCK_NOT_AVAILABLE.equals(ex.getSQLState())) {
                    throw new RetryLaterException(HttpStatus.SERVICE_UNAVAILABLE, ErrorCodes.SERVICE_UNAVAILABLE,
                            Overload.MESSAGE, Overload.RETRY_AFTER_SECONDS);
                }
                throw ex;
            }
            return null;
        });
    }

    /** PostgreSQL is the product; H2 only runs tests and has no such lock. Anything else must be decided first. */
    private static String lockSql(Connection con) throws SQLException {
        String db = con.getMetaData().getDatabaseProductName();
        return switch (db) {
            case "PostgreSQL" -> LOCK_SQL;
            case "H2" -> "";
            default -> throw new IllegalStateException("No commit-order lock defined for database " + db);
        };
    }
}

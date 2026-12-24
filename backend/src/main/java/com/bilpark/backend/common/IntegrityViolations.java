package com.bilpark.backend.common;

import java.sql.SQLException;

/**
 * What a DataIntegrityViolationException really is. Only a duplicate is an answer to the client; a missing or invalid
 * column is a server fault.
 */
public final class IntegrityViolations {
    private IntegrityViolations() {}

    /** The database's own error in the cause chain, or null. */
    private static SQLException sql(Throwable ex) {
        int depth = 0;
        for (Throwable t = ex; t != null && depth < 20; t = t.getCause() == t ? null : t.getCause(), depth++) {
            if (t instanceof SQLException s && s.getSQLState() != null) return s;
        }
        return null;
    }

    /** UNIQUE or PRIMARY KEY (SQLState 23505). */
    public static boolean isDuplicate(Throwable ex) {
        SQLException s = sql(ex);
        return s != null && "23505".equals(s.getSQLState());
    }

    /**
     * A duplicate in a column that is not the generated id. Asked this way round because the constraint has no fixed
     * name: on the live database Hibernate named the plate's unique constraint at random, the primary key is "..._pkey".
     */
    public static boolean isDuplicateValue(Throwable ex) {
        SQLException s = sql(ex);
        if (s == null || !"23505".equals(s.getSQLState())) return false;
        String m = String.valueOf(s.getMessage());
        return !m.contains("_pkey") && !m.contains("PRIMARY KEY ON"); // PostgreSQL / H2
    }

    /** NOT NULL (23502) or CHECK (23514, H2 23513). */
    public static boolean isMissingOrInvalidColumn(Throwable ex) {
        SQLException s = sql(ex);
        if (s == null) return false;
        return switch (s.getSQLState()) {
            case "23502", "23514", "23513" -> true;
            default -> false;
        };
    }
}

package com.bilpark.backend.common;

import java.time.LocalDate;
import java.time.format.DateTimeParseException;

/** yyyy-MM-dd request values. */
public final class Days {
    private Days() {}

    /**
     * Like LocalDate.parse, but a year outside 1-9999 is a parse error too: LocalDate accepts "+999999999-12-31",
     * and the later plusDays / SQL timestamp would fail as a server error.
     */
    public static LocalDate parse(String raw) {
        String s = raw.trim();
        LocalDate d = LocalDate.parse(s);
        if (d.getYear() < 1 || d.getYear() > 9999) throw new DateTimeParseException("Year out of range", s, 0);
        return d;
    }
}

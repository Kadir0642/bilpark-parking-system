package com.bilpark.backend.common;

import org.springframework.data.domain.PageRequest;
import org.springframework.data.domain.Sort;

/** Page parameters from a request, pulled into the allowed range: bad paging is never a server error. */
public final class Paging {
    private Paging() {}

    public static final int MAX_SIZE = 200;

    /** page below 0 counts as 0, size is kept in 1..200; the offset always fits an int (JPA setFirstResult). */
    public static PageRequest of(int page, int size, Sort sort) {
        int s = Math.max(1, Math.min(size, MAX_SIZE));
        int p = Math.max(0, Math.min(page, Integer.MAX_VALUE / s - 1));
        return PageRequest.of(p, s, sort);
    }

    public static PageRequest of(int page, int size) {
        return of(page, size, Sort.unsorted());
    }
}

package com.bilpark.backend.audit;

import com.bilpark.backend.common.PlateMasker;
import com.bilpark.backend.model.ErrorLog;
import com.bilpark.backend.repository.ErrorLogRepository;
import jakarta.servlet.http.HttpServletRequest;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.data.domain.PageRequest;
import org.springframework.security.core.Authentication;
import org.springframework.security.core.context.SecurityContextHolder;
import org.springframework.stereotype.Service;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.TransactionDefinition;
import org.springframework.transaction.support.TransactionTemplate;
import org.springframework.web.context.request.RequestAttributes;
import org.springframework.web.context.request.RequestContextHolder;
import org.springframework.web.context.request.ServletRequestAttributes;
import org.springframework.web.servlet.HandlerMapping;

import java.io.PrintWriter;
import java.io.StringWriter;
import java.time.Clock;
import java.time.LocalDateTime;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Deque;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.regex.Pattern;

/**
 * Logs unexpected server errors (stack trace) and keeps them for the developer's "recent errors" view.
 * The same exception class on the same endpoint is written at most once a minute, so a broken or hostile client
 * cannot flood the log or the table; the next line says how many were left out.
 * Licence plates are masked in both places (database messages quote the row).
 * Written in its own transaction (the failing request's transaction may be rolling back);
 * when the database itself is down the error stays in a small in-memory buffer.
 * Never stores request bodies or passwords; only path, exception class, message and a short stack.
 */
@Service
public class ErrorLogService {

    private static final Logger log = LoggerFactory.getLogger(ErrorLogService.class);
    private static final int MEMORY_SIZE = 100;
    private static final int STACK_LINES = 15;

    private final ErrorLogRepository repository;
    private final TransactionTemplate tx;
    private final Clock clock;
    private final Deque<ErrorLog> memory = new ArrayDeque<>();

    static final long REPEAT_MILLIS = 60_000;
    private static final int MAX_KEYS = 500;

    private static final class Seen {
        long writtenAt;
        long skipped;
    }

    private final Map<String, Seen> seen = new HashMap<>(); // guarded by itself

    public ErrorLogService(ErrorLogRepository repository, PlatformTransactionManager txManager, Clock clock) {
        this.repository = repository;
        this.tx = new TransactionTemplate(txManager);
        this.tx.setPropagationBehavior(TransactionDefinition.PROPAGATION_REQUIRES_NEW);
        this.clock = clock;
    }

    /** Best effort: never throws. */
    public void record(Throwable ex, String errorCode) {
        try {
            HttpServletRequest req = currentRequest();
            String endpoint = endpoint(req);
            long skipped = admit(ex.getClass().getName() + " " + endpoint);
            if (skipped < 0) return;
            log.error("Unexpected error at {}{}\n{}", endpoint,
                    skipped == 0 ? "" : " (" + skipped + " repeats not logged)", redactedTrace(ex));

            ErrorLog e = new ErrorLog();
            e.setCreatedAt(LocalDateTime.now(clock));
            if (req != null) {
                e.setMethod(req.getMethod());
                e.setPath(cut(redact(req.getRequestURI()), 255));
            }
            e.setErrorCode(errorCode);
            e.setExceptionClass(cut(ex.getClass().getName(), 255));
            e.setMessage(cut(redact(ex.getMessage()), 1000));
            e.setStackExcerpt(stack(ex));
            Authentication a = SecurityContextHolder.getContext().getAuthentication();
            if (a != null && a.isAuthenticated() && !"anonymousUser".equals(a.getName())) e.setUsername(a.getName());

            synchronized (memory) {
                memory.addFirst(e);
                while (memory.size() > MEMORY_SIZE) memory.removeLast();
            }
            tx.executeWithoutResult(s -> repository.save(e));
        } catch (RuntimeException failure) {
            log.warn("Error log could not be stored: {}", failure.getClass().getSimpleName());
        }
    }

    /** -1 = written less than a minute ago, do not write; else how many repeats were left out since the last one. */
    private long admit(String key) {
        long now = clock.millis();
        synchronized (seen) {
            Seen s = seen.get(key);
            if (s == null) {
                if (seen.size() >= MAX_KEYS) seen.values().removeIf(x -> now - x.writtenAt >= REPEAT_MILLIS);
                if (seen.size() >= MAX_KEYS) return -1;
                s = new Seen();
                seen.put(key, s);
            } else if (now - s.writtenAt < REPEAT_MILLIS) {
                s.skipped++;
                return -1;
            }
            long skipped = s.skipped;
            s.skipped = 0;
            s.writtenAt = now;
            return skipped;
        }
    }

    /** "GET /api/admin/shifts/{id}": the mapping, not the raw path, so ids in the path do not defeat the throttle. */
    private static String endpoint(HttpServletRequest req) {
        if (req == null) return "-";
        Object pattern = req.getAttribute(HandlerMapping.BEST_MATCHING_PATTERN_ATTRIBUTE);
        return req.getMethod() + " " + (pattern != null ? pattern : redact(req.getRequestURI()));
    }

    // PostgreSQL quotes values in the error detail: "Key (current_plate)=(...)", "Failing row contains (...)"
    private static final Pattern SQL_KEY_VALUE = Pattern.compile("\\)=\\([^)]*\\)");
    private static final Pattern SQL_ROW = Pattern.compile("Failing row contains \\(.*");

    /** Text safe for the log: quoted row values removed, plates masked. */
    public static String redact(String text) {
        if (text == null) return null;
        String s = SQL_KEY_VALUE.matcher(text).replaceAll(")=(***)");
        s = SQL_ROW.matcher(s).replaceAll("Failing row contains (***)");
        return PlateMasker.maskText(s);
    }

    private static String redactedTrace(Throwable ex) {
        StringWriter w = new StringWriter();
        ex.printStackTrace(new PrintWriter(w));
        StringBuilder out = new StringBuilder();
        for (String line : w.toString().split("\\R")) {
            out.append(line.stripLeading().startsWith("at ") ? line : redact(line)).append('\n');
        }
        return out.toString();
    }

    /** Newest first. Falls back to the in-memory buffer when the database cannot be read. */
    public List<ErrorLog> recent(int limit) {
        int n = Math.max(1, Math.min(limit, 200));
        try {
            return repository.findAllByOrderByIdDesc(PageRequest.of(0, n));
        } catch (RuntimeException e) {
            synchronized (memory) {
                return new ArrayList<>(memory).subList(0, Math.min(n, memory.size()));
            }
        }
    }

    /** Errors since the given time (-1 when the database cannot be read). */
    public long countSince(LocalDateTime since) {
        try {
            return repository.countByCreatedAtGreaterThanEqual(since);
        } catch (RuntimeException e) {
            return -1;
        }
    }

    private static String stack(Throwable ex) {
        StringBuilder sb = new StringBuilder();
        StackTraceElement[] st = ex.getStackTrace();
        for (int i = 0; i < Math.min(STACK_LINES, st.length); i++) sb.append("at ").append(st[i]).append('\n');
        Throwable cause = ex.getCause();
        if (cause != null && cause != ex) {
            sb.append("Caused by: ").append(cause.getClass().getName());
        }
        return sb.toString();
    }

    private static HttpServletRequest currentRequest() {
        RequestAttributes attrs = RequestContextHolder.getRequestAttributes();
        return attrs instanceof ServletRequestAttributes sra ? sra.getRequest() : null;
    }

    private static String cut(String s, int max) {
        if (s == null) return null;
        return s.length() <= max ? s : s.substring(0, max);
    }
}

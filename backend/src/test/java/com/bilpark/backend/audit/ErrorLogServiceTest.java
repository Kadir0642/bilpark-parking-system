package com.bilpark.backend.audit;

import com.bilpark.backend.model.ErrorLog;
import com.bilpark.backend.repository.ErrorLogRepository;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.mockito.ArgumentCaptor;
import org.springframework.boot.test.system.CapturedOutput;
import org.springframework.boot.test.system.OutputCaptureExtension;
import org.springframework.mock.web.MockHttpServletRequest;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.web.context.request.RequestContextHolder;
import org.springframework.web.context.request.ServletRequestAttributes;
import org.springframework.web.servlet.HandlerMapping;

import java.time.Clock;
import java.time.Instant;
import java.time.ZoneId;
import java.util.concurrent.atomic.AtomicLong;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.times;
import static org.mockito.Mockito.verify;

/** One line and one row per exception class and endpoint per minute, without plates. */
@ExtendWith(OutputCaptureExtension.class)
class ErrorLogServiceTest {

    private final AtomicLong now = new AtomicLong(1_800_000_000_000L);
    private final Clock clock = new Clock() {
        @Override public ZoneId getZone() { return ZoneId.of("Europe/Istanbul"); }
        @Override public Clock withZone(ZoneId z) { return this; }
        @Override public Instant instant() { return Instant.ofEpochMilli(now.get()); }
    };
    private final ErrorLogRepository repo = mock(ErrorLogRepository.class);
    private final ErrorLogService service = new ErrorLogService(repo, mock(PlatformTransactionManager.class), clock);

    @AfterEach
    void reset() {
        RequestContextHolder.resetRequestAttributes();
    }

    private void on(String method, String uri, String pattern) {
        MockHttpServletRequest r = new MockHttpServletRequest(method, uri);
        r.setAttribute(HandlerMapping.BEST_MATCHING_PATTERN_ATTRIBUTE, pattern);
        RequestContextHolder.setRequestAttributes(new ServletRequestAttributes(r));
    }

    @Test
    void repeatsWithinAMinuteAreCountedNotWritten(CapturedOutput output) {
        for (int i = 0; i < 50; i++) { // a different id each time: still one endpoint
            on("POST", "/api/admin/records/" + i + "/cancel", "/api/admin/records/{id}/cancel");
            service.record(new IllegalStateException("boom"), "INTERNAL_ERROR");
        }
        verify(repo, times(1)).save(any());

        on("GET", "/api/me", "/api/me"); // another endpoint and another exception have their own minute
        service.record(new IllegalStateException("boom"), "INTERNAL_ERROR");
        service.record(new NullPointerException("npe"), "INTERNAL_ERROR");
        verify(repo, times(3)).save(any());

        now.addAndGet(ErrorLogService.REPEAT_MILLIS);
        on("POST", "/api/admin/records/7/cancel", "/api/admin/records/{id}/cancel");
        service.record(new IllegalStateException("boom"), "INTERNAL_ERROR");
        verify(repo, times(4)).save(any());
        assertThat(output).contains("(49 repeats not logged)")
                .contains("java.lang.IllegalStateException: boom").contains("at com.bilpark.backend.audit.ErrorLogServiceTest");
    }

    @Test
    void platesNeverReachTheLogOrTheTable(CapturedOutput output) {
        on("POST", "/api/parking/check-in", "/api/parking/check-in");
        service.record(new IllegalStateException("34 ABC 123 failed", new RuntimeException(
                "ERROR: duplicate key\n  Detail: Key (current_plate)=(WXYZ) already exists.\n"
                        + "  Detail: Failing row contains (17, 06DEF45, Ayşe).")), "INTERNAL_ERROR");
        ArgumentCaptor<ErrorLog> row = ArgumentCaptor.forClass(ErrorLog.class);
        verify(repo).save(row.capture());
        assertThat(row.getValue().getMessage()).doesNotContain("ABC").contains("failed");
        assertThat(output.getAll()).contains("duplicate key").contains("Key (current_plate)=(***)")
                .doesNotContain("34 ABC 123").doesNotContain("WXYZ").doesNotContain("06DEF45").doesNotContain("Ayşe");
    }
}

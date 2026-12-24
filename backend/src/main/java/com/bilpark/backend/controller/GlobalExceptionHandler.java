package com.bilpark.backend.controller;

import com.bilpark.backend.audit.ErrorLogService;
import com.bilpark.backend.common.ApiException;
import com.bilpark.backend.common.ErrorCodes;
import com.bilpark.backend.common.IntegrityViolations;
import com.bilpark.backend.common.Overload;
import com.bilpark.backend.common.RequestBodyLimitFilter;
import jakarta.persistence.OptimisticLockException;
import jakarta.servlet.http.HttpServletResponse;
import jakarta.validation.ConstraintViolationException;
import org.apache.tomcat.util.http.InvalidParameterException;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.dao.DataIntegrityViolationException;
import org.springframework.dao.PessimisticLockingFailureException;
import org.springframework.http.HttpStatus;
import org.springframework.http.HttpStatusCode;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.http.converter.HttpMessageNotReadableException;
import org.springframework.orm.ObjectOptimisticLockingFailureException;
import org.springframework.security.access.AccessDeniedException;
import org.springframework.validation.FieldError;
import org.springframework.web.ErrorResponse;
import org.springframework.web.HttpMediaTypeNotSupportedException;
import org.springframework.web.HttpRequestMethodNotSupportedException;
import org.springframework.web.bind.MethodArgumentNotValidException;
import org.springframework.web.bind.MissingServletRequestParameterException;
import org.springframework.web.bind.annotation.ExceptionHandler;
import org.springframework.web.bind.annotation.RestControllerAdvice;
import org.springframework.web.context.request.async.AsyncRequestNotUsableException;
import org.springframework.web.context.request.async.AsyncRequestTimeoutException;
import org.springframework.web.method.annotation.HandlerMethodValidationException;
import org.springframework.web.method.annotation.MethodArgumentTypeMismatchException;
import org.springframework.web.server.ResponseStatusException;
import org.springframework.web.servlet.resource.NoResourceFoundException;

import java.io.IOException;
import java.sql.SQLException;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.stream.Collectors;

/**
 * Global exception handler. Every error body is {"error": "<Turkish message>", "code": "<ErrorCodes>"}.
 * Raw SQL / internal messages never reach the client.
 *
 * What the status promises (docs/api-ozet-ve-hata.md): 4xx = the request is refused for good, the field app drops a
 * queued entry; 500 / 503 = the server's problem, the app keeps the entry and sends it again. So an unknown
 * exception must never become a 4xx. A value the caller got wrong is checked where it is read (ApiException), not
 * guessed here from the exception type.
 */
@RestControllerAdvice
public class GlobalExceptionHandler {

    private static final Logger log = LoggerFactory.getLogger(GlobalExceptionHandler.class);

    private final ErrorLogService errorLogService; // 500s are kept for the developer's recent-errors view

    public GlobalExceptionHandler(ErrorLogService errorLogService) {
        this.errorLogService = errorLogService;
    }

    static final String CONFLICT_MSG = "Kayıt çakışması: bu işlem başka bir işlemle aynı anda yapıldı veya kayıt zaten var.";
    static final String UNEXPECTED_MSG = "Beklenmeyen bir hata oluştu. Lütfen tekrar deneyin.";
    static final String LOCK_MSG = "Araç aynı anda başka bir cihazda işleniyor, lütfen tekrar deneyin.";

    /**
     * JSON whatever the Accept header says. Otherwise an error on the live stream (Accept: text/event-stream) cannot
     * be written, and the client gets the container's error page instead of the real status and code.
     */
    private static ResponseEntity.BodyBuilder reply(HttpStatusCode status) {
        return ResponseEntity.status(status).contentType(MediaType.APPLICATION_JSON);
    }

    private static ResponseEntity<Map<String, String>> body(HttpStatus status, String code, String message) {
        Map<String, String> m = new LinkedHashMap<>();
        m.put("error", message);
        m.put("code", code);
        return reply(status).body(m);
    }

    /**
     * Database not reachable in time (pool timeout, connection refused): 503 + Retry-After, not 500/400.
     * Not stored in the error log (that write would wait for a connection too) and logged at most every 10 s.
     */
    static ResponseEntity<Map<String, String>> unavailable(Throwable ex) {
        if (Overload.shouldLog()) {
            log.warn("Veritabanına zamanında ulaşılamadı, 503: {}", ex.toString());
        }
        Map<String, String> m = new LinkedHashMap<>();
        m.put("error", Overload.MESSAGE);
        m.put("code", ErrorCodes.SERVICE_UNAVAILABLE);
        return reply(HttpStatus.SERVICE_UNAVAILABLE)
                .header("Retry-After", String.valueOf(Overload.RETRY_AFTER_SECONDS)).body(m);
    }

    /** Another transaction was in the way and nothing was committed: 503, the client sends the same request again. */
    private static ResponseEntity<Map<String, String>> tryAgain(Throwable ex) {
        log.warn("Transient lock failure, 503: {}", ex.getClass().getSimpleName());
        return reply(HttpStatus.SERVICE_UNAVAILABLE).header("Retry-After", "1")
                .body(body(HttpStatus.SERVICE_UNAVAILABLE, ErrorCodes.SERVICE_UNAVAILABLE, LOCK_MSG).getBody());
    }

    @ExceptionHandler(ApiException.class)
    public ResponseEntity<Map<String, String>> handleApi(ApiException ex) {
        if (ex instanceof com.bilpark.backend.common.RetryLaterException rl) {
            Map<String, String> m = new LinkedHashMap<>();
            m.put("error", rl.getMessage());
            m.put("code", rl.getCode());
            return reply(rl.getStatus())
                    .header("Retry-After", String.valueOf(rl.getRetryAfterSeconds())).body(m);
        }
        return body(ex.getStatus(), ex.getCode(), ex.getMessage());
    }

    @ExceptionHandler(MethodArgumentNotValidException.class)
    public ResponseEntity<Map<String, String>> handleValidation(MethodArgumentNotValidException ex) {
        String msg = ex.getBindingResult().getFieldErrors().stream()
                .map(FieldError::getDefaultMessage)
                .collect(Collectors.joining(", "));
        return body(HttpStatus.BAD_REQUEST, ErrorCodes.VALIDATION_ERROR, msg.isBlank() ? "Geçersiz istek." : msg);
    }

    @ExceptionHandler(ConstraintViolationException.class)
    public ResponseEntity<Map<String, String>> handleConstraint(ConstraintViolationException ex) {
        String msg = ex.getConstraintViolations().stream()
                .map(cv -> cv.getMessage())
                .collect(Collectors.joining(", "));
        return body(HttpStatus.BAD_REQUEST, ErrorCodes.VALIDATION_ERROR, msg.isBlank() ? "Geçersiz istek." : msg);
    }

    @ExceptionHandler(HandlerMethodValidationException.class)
    public ResponseEntity<Map<String, String>> handleMethodValidation(HandlerMethodValidationException ex) {
        return body(HttpStatus.BAD_REQUEST, ErrorCodes.VALIDATION_ERROR, "Geçersiz istek parametresi.");
    }

    @ExceptionHandler(MissingServletRequestParameterException.class)
    public ResponseEntity<Map<String, String>> handleMissingParam(MissingServletRequestParameterException ex) {
        return body(HttpStatus.BAD_REQUEST, ErrorCodes.BAD_REQUEST,
                "Eksik parametre: " + ex.getParameterName());
    }

    @ExceptionHandler(MethodArgumentTypeMismatchException.class)
    public ResponseEntity<Map<String, String>> handleTypeMismatch(MethodArgumentTypeMismatchException ex) {
        return body(HttpStatus.BAD_REQUEST, ErrorCodes.BAD_REQUEST,
                "Geçersiz parametre değeri: " + ex.getName());
    }

    @ExceptionHandler(HttpMessageNotReadableException.class)
    public ResponseEntity<Map<String, String>> handleUnreadable(HttpMessageNotReadableException ex) {
        if (RequestBodyLimitFilter.isTooLarge(ex)) return tooLarge();
        return body(HttpStatus.BAD_REQUEST, ErrorCodes.BAD_REQUEST, "İstek gövdesi okunamadı veya hatalı biçimde.");
    }

    @ExceptionHandler(HttpRequestMethodNotSupportedException.class)
    public ResponseEntity<Map<String, String>> handleMethodNotSupported(HttpRequestMethodNotSupportedException ex) {
        return body(HttpStatus.METHOD_NOT_ALLOWED, ErrorCodes.BAD_REQUEST, "Bu istek yöntemi desteklenmiyor.");
    }

    @ExceptionHandler(HttpMediaTypeNotSupportedException.class)
    public ResponseEntity<Map<String, String>> handleMediaType(HttpMediaTypeNotSupportedException ex) {
        return body(HttpStatus.UNSUPPORTED_MEDIA_TYPE, ErrorCodes.BAD_REQUEST, "Desteklenmeyen içerik türü.");
    }

    @ExceptionHandler(NoResourceFoundException.class)
    public ResponseEntity<Map<String, String>> handleNoResource(NoResourceFoundException ex) {
        return body(HttpStatus.NOT_FOUND, ErrorCodes.NOT_FOUND, "Kaynak bulunamadı.");
    }

    // Spring Security denials (incl. @PreAuthorize and the service's own zone checks) stay 403
    @ExceptionHandler(AccessDeniedException.class)
    public ResponseEntity<Map<String, String>> handleAccessDenied(AccessDeniedException ex) {
        String m = ex.getMessage();
        if (m == null || m.isBlank() || "Access Denied".equalsIgnoreCase(m) || "Access is denied".equalsIgnoreCase(m)) {
            m = "Bu işlem için yetkiniz yok.";
        }
        return body(HttpStatus.FORBIDDEN, ErrorCodes.FORBIDDEN, m);
    }

    @ExceptionHandler(DataIntegrityViolationException.class)
    public ResponseEntity<Map<String, String>> handleIntegrity(DataIntegrityViolationException ex) {
        // A missing or impossible column value is our bug, not a duplicate: a 409 would drop the queued entry
        if (IntegrityViolations.isMissingOrInvalidColumn(ex)) return handleGeneric(ex);
        log.warn("Data integrity violation: {}", ErrorLogService.redact(ex.getMostSpecificCause().getMessage()));
        return body(HttpStatus.CONFLICT, ErrorCodes.CONFLICT, CONFLICT_MSG);
    }

    @ExceptionHandler({PessimisticLockingFailureException.class,
            ObjectOptimisticLockingFailureException.class,
            OptimisticLockException.class})
    public ResponseEntity<Map<String, String>> handleLocking(Exception ex) {
        return tryAgain(ex);
    }

    // Any other database error: its message may contain SQL, so it never reaches the client
    @ExceptionHandler({org.springframework.dao.DataAccessException.class,
            jakarta.persistence.PersistenceException.class,
            org.hibernate.HibernateException.class})
    public ResponseEntity<Map<String, String>> handleDataAccess(Exception ex) {
        if (Overload.isDatabaseUnavailable(ex)) return unavailable(ex);
        if (Overload.isTransientConflict(ex)) return tryAgain(ex);
        errorLogService.record(ex, ErrorCodes.INTERNAL_ERROR);
        return body(HttpStatus.INTERNAL_SERVER_ERROR, ErrorCodes.INTERNAL_ERROR,
                "Veritabanı hatası oluştu. Lütfen tekrar deneyin.");
    }

    // Tomcat: a query string or form it cannot decode ("?plate=%"), found when the first parameter is read
    @ExceptionHandler(InvalidParameterException.class)
    public ResponseEntity<Map<String, String>> handleBadParameters(InvalidParameterException ex) {
        HttpStatus own = HttpStatus.resolve(ex.getErrorCode());
        if (own != null && own.value() == 413) return tooLarge();
        return body(own != null && own.is4xxClientError() ? own : HttpStatus.BAD_REQUEST, ErrorCodes.BAD_REQUEST,
                "Geçersiz istek parametresi.");
    }

    private static ResponseEntity<Map<String, String>> tooLarge() {
        Map<String, String> m = new LinkedHashMap<>();
        m.put("error", RequestBodyLimitFilter.MESSAGE);
        m.put("code", ErrorCodes.PAYLOAD_TOO_LARGE);
        return reply(HttpStatusCode.valueOf(413)).header("Connection", "close").body(m);
    }

    // Was 400 with the raw message until December 2026, which made the field app delete queued entries
    @ExceptionHandler(RuntimeException.class)
    public ResponseEntity<Map<String, String>> handleRuntime(RuntimeException ex) {
        return handleGeneric(ex);
    }

    // The client went away (closed tab, dropped network) while we were writing, typically on the SSE stream.
    // The response is already unusable, so nothing is logged as an error, stored, or written back.
    // Other IOExceptions (e.g. file read failures) are still treated as unexpected errors.
    // AsyncRequestTimeoutException: an SSE stream reached its 30 minutes; it has long been answered with 200.
    @ExceptionHandler({AsyncRequestNotUsableException.class, AsyncRequestTimeoutException.class, IOException.class})
    public ResponseEntity<Map<String, String>> handleIo(Exception ex, HttpServletResponse response) {
        if (isClientDisconnect(ex)) {
            log.debug("Client disconnected: {}", ex.getMessage());
            return null; // no body; the response is not touched
        }
        return handleGeneric(ex);
    }

    static boolean isClientDisconnect(Throwable ex) {
        for (Throwable t = ex; t != null; t = t.getCause() == t ? null : t.getCause()) {
            if (t instanceof SQLException) return false; // a broken DATABASE connection also says "Broken pipe"
            if (t instanceof AsyncRequestNotUsableException || t instanceof AsyncRequestTimeoutException) return true;
            if ("org.apache.catalina.connector.ClientAbortException".equals(t.getClass().getName())) return true;
            if (t instanceof IOException) {
                String m = t.getMessage();
                if (m != null && (m.contains("Broken pipe") || m.contains("Connection reset by peer"))) return true;
            }
        }
        return false;
    }

    @ExceptionHandler(Exception.class)
    public ResponseEntity<Map<String, String>> handleGeneric(Exception ex) {
        // e.g. CannotCreateTransactionException (not a DataAccessException) when the pool times out
        if (Overload.isDatabaseUnavailable(ex)) return unavailable(ex);
        if (Overload.isTransientConflict(ex)) return tryAgain(ex);
        if (isClientDisconnect(ex)) return null; // e.g. HttpMessageNotWritableException around a broken pipe
        if (ex instanceof ErrorResponse own && own.getStatusCode().is4xxClientError()) return ownStatus(ex, own);
        errorLogService.record(ex, ErrorCodes.INTERNAL_ERROR);
        if (ex instanceof ErrorResponse own) {
            return reply(own.getStatusCode()).headers(own.getHeaders())
                    .body(body(HttpStatus.INTERNAL_SERVER_ERROR, ErrorCodes.INTERNAL_ERROR, UNEXPECTED_MSG).getBody());
        }
        return body(HttpStatus.INTERNAL_SERVER_ERROR, ErrorCodes.INTERNAL_ERROR, UNEXPECTED_MSG);
    }

    /** Spring's own request errors (406, missing header ...) and ResponseStatusException keep their status. */
    private static ResponseEntity<Map<String, String>> ownStatus(Exception ex, ErrorResponse own) {
        String code = switch (own.getStatusCode().value()) {
            case 401 -> ErrorCodes.UNAUTHORIZED;
            case 403 -> ErrorCodes.FORBIDDEN;
            case 404 -> ErrorCodes.NOT_FOUND;
            case 409 -> ErrorCodes.CONFLICT;
            default -> ErrorCodes.BAD_REQUEST;
        };
        String reason = ex instanceof ResponseStatusException rs ? rs.getReason() : null;
        Map<String, String> m = new LinkedHashMap<>();
        m.put("error", reason == null || reason.isBlank() ? "Geçersiz istek." : reason);
        m.put("code", code);
        return reply(own.getStatusCode()).headers(own.getHeaders()).body(m);
    }
}

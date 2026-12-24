package com.bilpark.backend.common;

import jakarta.servlet.FilterChain;
import jakarta.servlet.ReadListener;
import jakarta.servlet.ServletException;
import jakarta.servlet.ServletInputStream;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletRequestWrapper;
import jakarta.servlet.http.HttpServletResponse;
import org.springframework.core.Ordered;
import org.springframework.core.annotation.Order;
import org.springframework.stereotype.Component;
import org.springframework.web.cors.CorsConfiguration;
import org.springframework.web.cors.CorsConfigurationSource;
import org.springframework.web.cors.DefaultCorsProcessor;
import org.springframework.web.filter.OncePerRequestFilter;

import java.io.BufferedReader;
import java.io.IOException;
import java.io.InputStreamReader;
import java.nio.charset.Charset;
import java.nio.charset.StandardCharsets;

/**
 * Request body limit: 256 KB for every request, 413 PAYLOAD_TOO_LARGE above it. The largest real body is an
 * announcement or a tariff, a few KB. A declared length is checked before anything is read; a body without one
 * (chunked) is counted while it is read. Form posts have the same limit in Tomcat (max-http-form-post-size).
 */
@Component
@Order(Ordered.HIGHEST_PRECEDENCE)
public class RequestBodyLimitFilter extends OncePerRequestFilter {

    public static final int MAX_BYTES = 256 * 1024;
    public static final String MESSAGE = "İstek çok büyük.";

    /** Thrown by the body stream; GlobalExceptionHandler answers 413 when it surfaces inside a controller. */
    public static final class BodyTooLargeException extends IOException {
        BodyTooLargeException() { super("Request body over " + MAX_BYTES + " bytes"); }
    }

    private final CorsConfigurationSource cors;

    public RequestBodyLimitFilter(CorsConfigurationSource corsConfigurationSource) {
        this.cors = corsConfigurationSource;
    }

    @Override
    protected void doFilterInternal(HttpServletRequest request, HttpServletResponse response, FilterChain chain)
            throws ServletException, IOException {
        long declared = request.getContentLengthLong();
        if (declared > MAX_BYTES) {
            refuse(request, response);
            return;
        }
        if (declared >= 0) {
            chain.doFilter(request, response); // the container never hands out more than the declared length
            return;
        }
        try {
            chain.doFilter(new CountedRequest(request), response);
        } catch (IOException | ServletException | RuntimeException e) {
            // read by a filter, before any controller
            if (!isTooLarge(e) || response.isCommitted()) throw e;
            response.reset();
            refuse(request, response);
        }
    }

    public static boolean isTooLarge(Throwable ex) {
        int depth = 0;
        for (Throwable t = ex; t != null && depth < 20; t = t.getCause() == t ? null : t.getCause(), depth++) {
            if (t instanceof BodyTooLargeException) return true;
        }
        return false;
    }

    /** Runs before the security chain, so the CORS headers are added here: the panel must be able to read the answer. */
    private void refuse(HttpServletRequest request, HttpServletResponse response) throws IOException {
        CorsConfiguration config = cors.getCorsConfiguration(request);
        if (config != null && !new DefaultCorsProcessor().processRequest(config, request, response)) return;
        response.setStatus(HttpServletResponse.SC_REQUEST_ENTITY_TOO_LARGE);
        response.setHeader("Connection", "close"); // the rest of the body is not wanted
        response.setContentType("application/json;charset=UTF-8");
        response.getOutputStream().write(("{\"error\":\"" + MESSAGE + "\",\"code\":\"" + ErrorCodes.PAYLOAD_TOO_LARGE
                + "\"}").getBytes(StandardCharsets.UTF_8));
    }

    private static final class CountedRequest extends HttpServletRequestWrapper {
        private ServletInputStream stream;
        private BufferedReader reader;

        CountedRequest(HttpServletRequest request) { super(request); }

        @Override
        public ServletInputStream getInputStream() throws IOException {
            if (stream == null) stream = new CountedStream(super.getInputStream());
            return stream;
        }

        @Override
        public BufferedReader getReader() throws IOException {
            if (reader == null) {
                String enc = getCharacterEncoding();
                reader = new BufferedReader(new InputStreamReader(getInputStream(),
                        enc != null ? Charset.forName(enc) : StandardCharsets.UTF_8));
            }
            return reader;
        }
    }

    private static final class CountedStream extends ServletInputStream {
        private final ServletInputStream in;
        private long count;

        CountedStream(ServletInputStream in) { this.in = in; }

        private void add(int n) throws IOException {
            if (n > 0 && (count += n) > MAX_BYTES) throw new BodyTooLargeException();
        }

        @Override
        public int read() throws IOException {
            int b = in.read();
            if (b >= 0) add(1);
            return b;
        }

        @Override
        public int read(byte[] b, int off, int len) throws IOException {
            int n = in.read(b, off, len);
            add(n);
            return n;
        }

        @Override public int available() throws IOException { return in.available(); }
        @Override public void close() throws IOException { in.close(); }
        @Override public boolean isFinished() { return in.isFinished(); }
        @Override public boolean isReady() { return in.isReady(); }
        @Override public void setReadListener(ReadListener listener) { in.setReadListener(listener); }
    }
}

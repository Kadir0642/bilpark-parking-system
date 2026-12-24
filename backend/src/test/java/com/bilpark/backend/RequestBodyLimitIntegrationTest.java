package com.bilpark.backend;

import com.bilpark.backend.common.RequestBodyLimitFilter;
import com.jayway.jsonpath.JsonPath;
import org.junit.jupiter.api.Test;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.web.server.LocalServerPort;
import org.springframework.test.context.ActiveProfiles;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.net.Socket;
import java.net.SocketException;
import java.nio.charset.StandardCharsets;

import static org.junit.jupiter.api.Assertions.*;

/** Request body limit 256 KB, over real HTTP: declared length, chunked, form posts, and just inside the limit. */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT)
@ActiveProfiles("test")
class RequestBodyLimitIntegrationTest {

    private static final int LIMIT = 256 * 1024;
    private static final String JSON = "application/json";
    private static final String FORM = "application/x-www-form-urlencoded";

    @LocalServerPort int port;

    /** Correct login, padded with spaces inside the JSON to exactly the given size. */
    private static byte[] login(int size) {
        String start = "{\"username\":\"admin\",\"password\":\"test-admin-pass\"";
        return (start + " ".repeat(size - start.length() - 1) + "}").getBytes(StandardCharsets.US_ASCII);
    }

    private static byte[] form(int size) {
        String start = "plate=34ABC123&x=";
        return (start + "a".repeat(size - start.length())).getBytes(StandardCharsets.US_ASCII);
    }

    /** chunked = no declared length; body null = only the headers are sent. Returns the whole answer (up to the close when a body is sent). */
    private String send(String method, String path, String type, String token, int declared, byte[] body, boolean chunked)
            throws Exception {
        try (Socket s = new Socket("localhost", port)) {
            s.setSoTimeout(15_000);
            OutputStream out = s.getOutputStream();
            out.write((method + " " + path + " HTTP/1.1\r\nHost: localhost\r\nOrigin: https://example.org\r\n"
                    + "Content-Type: " + type + "\r\nConnection: close\r\n"
                    + (token != null ? "Authorization: Bearer " + token + "\r\n" : "")
                    + (chunked ? "Transfer-Encoding: chunked" : "Content-Length: " + declared)
                    + "\r\n\r\n").getBytes(StandardCharsets.US_ASCII));
            try {
                if (body != null && !chunked) out.write(body);
                if (body != null && chunked) {
                    for (int i = 0; i < body.length; i += 8192) {
                        int n = Math.min(8192, body.length - i);
                        out.write((Integer.toHexString(n) + "\r\n").getBytes(StandardCharsets.US_ASCII));
                        out.write(body, i, n);
                        out.write("\r\n".getBytes(StandardCharsets.US_ASCII));
                    }
                    out.write("0\r\n\r\n".getBytes(StandardCharsets.US_ASCII));
                }
                out.flush();
            } catch (SocketException answeredBeforeTheEnd) {
                // the answer is still read below
            }
            ByteArrayOutputStream in = new ByteArrayOutputStream();
            byte[] buf = new byte[8192];
            for (int n; (n = s.getInputStream().read(buf)) > 0; ) {
                in.write(buf, 0, n);
                // the container still waits for the announced body before it closes, so stop at the end of the answer
                if (body == null && in.toString(StandardCharsets.UTF_8).endsWith("}")) break;
            }
            return in.toString(StandardCharsets.UTF_8);
        }
    }

    private static void assertRefused(String answer) {
        assertTrue(answer.startsWith("HTTP/1.1 413"), answer);
        assertTrue(answer.contains("\"code\":\"PAYLOAD_TOO_LARGE\""), answer);
        assertTrue(answer.contains(RequestBodyLimitFilter.MESSAGE), answer);
        assertTrue(answer.contains("Access-Control-Allow-Origin: *"), answer);
        assertTrue(answer.toLowerCase().contains("connection: close"), answer);
        assertEquals(1, answer.split("HTTP/1.1 ", -1).length - 1, "one answer: " + answer);
    }

    @Test
    void declaredLengthOverTheLimitIsRefusedWithoutWaitingForTheBody() throws Exception {
        long t0 = System.nanoTime();
        assertRefused(send("POST", "/api/auth/login", JSON, null, LIMIT + 1, null, false));
        assertTrue((System.nanoTime() - t0) / 1e9 < 10, "answered before any body was sent");
        // a client that does send the body reads the answer, then the connection closes
        assertRefused(send("POST", "/api/auth/login", JSON, null, LIMIT + 1, login(LIMIT + 1), false));
    }

    @Test
    void chunkedBodyIsCutAtTheLimit() throws Exception {
        assertRefused(send("POST", "/api/auth/login", JSON, null, 0, login(LIMIT + 1), true));
        assertRefused(send("POST", "/api/auth/login", JSON, null, 0, login(4 * LIMIT), true));
        // a form in a PUT is read by a filter, before the security chain
        assertRefused(send("PUT", "/api/zones/1/name", FORM, null, 0, form(LIMIT + 1), true));
    }

    @Test
    void bodyOfExactlyTheLimitIsAccepted() throws Exception {
        for (boolean chunked : new boolean[]{false, true}) {
            String answer = send("POST", "/api/auth/login", JSON, null, LIMIT, login(LIMIT), chunked);
            assertTrue(answer.startsWith("HTTP/1.1 200"), answer);
        }
    }

    @Test
    void formPostsHaveTheSameLimit() throws Exception {
        String ok = send("POST", "/api/auth/login", JSON, null, 200, login(200), false);
        String token = JsonPath.read(ok.substring(ok.indexOf("{\""), ok.lastIndexOf('}') + 1), "$.token");
        assertRefused(send("POST", "/api/parking/fee-preview", FORM, token, LIMIT + 1, form(LIMIT + 1), false));
        String checkOut = "/api/parking/check-out";
        assertRefused(send("POST", checkOut, FORM, token, 0, form(LIMIT + 1), true));
        String inside = send("POST", checkOut, FORM, token, 0, form(LIMIT / 2), true);
        assertTrue(inside.startsWith("HTTP/1.1 404") && inside.contains("VEHICLE_NOT_FOUND"), inside);
    }
}

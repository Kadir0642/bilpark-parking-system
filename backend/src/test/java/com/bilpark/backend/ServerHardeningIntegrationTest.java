package com.bilpark.backend;

import com.bilpark.backend.auth.PasswordService;
import com.bilpark.backend.common.ApiException;
import com.bilpark.backend.common.ServerSignals;
import com.bilpark.backend.model.Role;
import com.bilpark.backend.model.User;
import com.bilpark.backend.model.Zone;
import com.bilpark.backend.repository.UserRepository;
import com.bilpark.backend.repository.ZoneRepository;
import com.jayway.jsonpath.JsonPath;
import com.zaxxer.hikari.HikariDataSource;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.web.server.LocalServerPort;
import org.springframework.boot.webmvc.test.autoconfigure.AutoConfigureMockMvc;
import org.springframework.http.MediaType;
import org.springframework.security.crypto.password.PasswordEncoder;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.context.TestPropertySource;
import org.springframework.test.web.servlet.MockMvc;

import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.util.UUID;

import static org.hamcrest.Matchers.startsWith;
import static org.junit.jupiter.api.Assertions.*;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.*;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.*;

/** Real Tomcat where it matters (query decoding), stale-user writes, health hints, CORS cache, build hints. */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT)
@AutoConfigureMockMvc
@ActiveProfiles("test")
@TestPropertySource(properties = {"bilpark.app.min-build=10", "bilpark.app.latest-build=abc"})
class ServerHardeningIntegrationTest {

    private static final String PASS = "Saglam-Test-1234";

    @LocalServerPort int port;
    @Autowired MockMvc mvc;
    @Autowired UserRepository users;
    @Autowired ZoneRepository zones;
    @Autowired PasswordEncoder encoder;
    @Autowired PasswordService passwords;
    @Autowired ServerSignals signals;
    @Autowired HikariDataSource pool;

    private User officer() {
        String name = "s_" + UUID.randomUUID().toString().substring(0, 12);
        return users.save(new User(name, encoder.encode(PASS), Role.OFFICER, zones.findById(1L).orElseThrow()));
    }

    private String login(String user, String pass) throws Exception {
        String body = mvc.perform(post("/api/auth/login").contentType(MediaType.APPLICATION_JSON)
                        .content("{\"username\":\"" + user + "\",\"password\":\"" + pass + "\"}"))
                .andExpect(status().isOk()).andReturn().getResponse().getContentAsString();
        return "Bearer " + JsonPath.read(body, "$.token");
    }

    /** Raw socket: HTTP clients refuse to send these. */
    private String raw(String target, String accept) throws Exception {
        return raw(target, accept, null);
    }

    private String raw(String target, String accept, String token) throws Exception {
        try (Socket s = new Socket("localhost", port)) {
            s.setSoTimeout(10_000);
            s.getOutputStream().write(("GET " + target + " HTTP/1.1\r\nHost: localhost\r\nAccept: " + accept
                    + (token != null ? "\r\nAuthorization: " + token : "") + "\r\nConnection: close\r\n\r\n").getBytes(StandardCharsets.US_ASCII));
            return new String(s.getInputStream().readAllBytes(), StandardCharsets.UTF_8);
        }
    }

    @Test
    void malformedPercentEncodingIs400NotAServerError() throws Exception {
        int before = signals.recentServerErrors();
        for (String q : new String[]{"plate=%", "plate=%zz", "plate=34%A"}) {
            String answer = raw("/api/parking/debt?" + q, "application/json");
            assertTrue(answer.startsWith("HTTP/1.1 400"), q + " -> " + answer);
        }
        String answer = raw("/api/health", "image/png");
        assertTrue(answer.startsWith("HTTP/1.1 406"), answer);
        assertEquals(before, signals.recentServerErrors());
    }

    /** The field app logs out on 401, so an error must keep its own status even where JSON was not asked for. */
    @Test
    void errorsKeepTheirStatusAndNeverTurnInto401() throws Exception {
        String token = login("tevfik", "test-officer-pass");
        String stream = raw("/api/events?since=x", "text/event-stream", token);
        assertTrue(stream.startsWith("HTTP/1.1 400"), stream);
        assertTrue(stream.contains("\"code\":\"BAD_REQUEST\""), stream);
        // refused by the security firewall, before any controller: goes through the container's error page
        String firewall = raw("/api//parking/spots", "application/json", token);
        assertTrue(firewall.startsWith("HTTP/1.1 400"), firewall);
        // the error page itself is not an open endpoint
        String direct = raw("/error", "application/json");
        assertTrue(direct.startsWith("HTTP/1.1 401"), direct);
    }

    @Test
    void passwordChangeKeepsAnAdminsChangeMadeMeanwhile() {
        User stale = users.findById(officer().getId()).orElseThrow(); // read at the start of the request
        Zone other = zones.findById(2L).orElseThrow();
        User admins = users.findById(stale.getId()).orElseThrow();
        admins.setActive(false);
        admins.setAssignedZone(other);
        users.save(admins);

        passwords.changeOwnPassword(stale, PASS, "Yeni-Sifre-7788");

        User now = users.findById(stale.getId()).orElseThrow();
        assertFalse(now.isActive(), "a deactivated account must not come back");
        assertEquals(other.getId(), now.getAssignedZone().getId());
        assertTrue(encoder.matches("Yeni-Sifre-7788", now.getPassword()));
    }

    @Test
    void passwordChangeLosesToAResetMadeMeanwhile() {
        User stale = users.findById(officer().getId()).orElseThrow();
        User reset = users.findById(stale.getId()).orElseThrow();
        reset.setPassword(encoder.encode("Yonetici-Verdi-1"));
        users.save(reset);
        ApiException e = assertThrows(ApiException.class,
                () -> passwords.changeOwnPassword(stale, PASS, "Yeni-Sifre-7788"));
        assertEquals("PASSWORD_MISMATCH", e.getCode());
        assertTrue(encoder.matches("Yonetici-Verdi-1", users.findById(stale.getId()).orElseThrow().getPassword()));
    }

    @Test
    void loginSetsAndLogoutClearsTheLoginTime() throws Exception {
        User u = officer();
        String token = login(u.getUsername(), PASS);
        assertNotNull(users.findById(u.getId()).orElseThrow().getLastLoginTime());
        mvc.perform(post("/api/auth/logout").header("Authorization", token)).andExpect(status().isOk());
        assertNull(users.findById(u.getId()).orElseThrow().getLastLoginTime());
    }

    @Test
    void healthKeepsItsTextAndAddsHints() throws Exception {
        users.count(); // any transaction
        mvc.perform(get("/api/health")).andExpect(status().isOk())
                .andExpect(content().string(startsWith("{\"status\":\"UP\",\"time\":\"")))
                .andExpect(jsonPath("$.lastDb").value("OK"))
                .andExpect(jsonPath("$.lastDbAt").isNotEmpty())
                .andExpect(jsonPath("$.recent5xx").isNumber());
    }

    @Test
    void preflightIsCachedAndExposedHeadersStay() throws Exception {
        mvc.perform(options("/api/parking/spots").header("Origin", "https://example.org")
                        .header("Access-Control-Request-Method", "GET")
                        .header("Access-Control-Request-Headers", "Authorization"))
                .andExpect(status().isOk()).andExpect(header().string("Access-Control-Max-Age", "7200"));
        mvc.perform(get("/api/health").header("Origin", "https://example.org"))
                .andExpect(header().string("Access-Control-Expose-Headers", "Retry-After, Content-Disposition"));
    }

    @Test
    void buildHintsAppearOnlyWhenTheyAreNumbers() throws Exception {
        mvc.perform(get("/api/license/status").header("Authorization", login("admin", "test-admin-pass")))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.minBuild").value(10))
                .andExpect(jsonPath("$.latestBuild").doesNotExist());
    }

    @Test
    void poolConnectionsHaveASocketTimeout() {
        assertEquals("60", String.valueOf(pool.getDataSourceProperties().get("socketTimeout")));
        assertEquals("true", String.valueOf(pool.getDataSourceProperties().get("tcpKeepAlive")));
    }
}

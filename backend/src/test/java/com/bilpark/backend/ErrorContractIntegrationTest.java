package com.bilpark.backend;

import com.bilpark.backend.model.ErrorLog;
import com.bilpark.backend.repository.ErrorLogRepository;
import com.bilpark.backend.service.ParkingService;
import com.jayway.jsonpath.JsonPath;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.beans.factory.annotation.Qualifier;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.system.CapturedOutput;
import org.springframework.boot.test.system.OutputCaptureExtension;
import org.springframework.boot.webmvc.test.autoconfigure.AutoConfigureMockMvc;
import org.springframework.dao.CannotAcquireLockException;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.context.bean.override.mockito.MockitoSpyBean;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.ResultActions;
import org.springframework.transaction.TransactionSystemException;
import org.springframework.web.bind.annotation.RequestMethod;
import org.springframework.web.server.ResponseStatusException;
import org.springframework.web.servlet.mvc.method.annotation.RequestMappingHandlerMapping;

import java.sql.SQLException;
import java.util.ArrayList;
import java.util.List;
import java.util.TreeSet;

import static org.hamcrest.Matchers.containsString;
import static org.hamcrest.Matchers.not;
import static org.junit.jupiter.api.Assertions.*;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyBoolean;
import static org.mockito.Mockito.doThrow;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.put;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.*;

/**
 * The field app deletes a queued entry on a 4xx and keeps it on 5xx: a server fault must never look like a refusal,
 * and a caller's mistake must never look like a server fault.
 */
@SpringBootTest
@AutoConfigureMockMvc
@ActiveProfiles("test")
@ExtendWith(OutputCaptureExtension.class)
class ErrorContractIntegrationTest {

    @Autowired MockMvc mvc;
    @Autowired ErrorLogRepository errorLogs;
    @Autowired @Qualifier("requestMappingHandlerMapping") RequestMappingHandlerMapping mappings;
    @MockitoSpyBean ParkingService parkingService;

    private String login(String user, String pass) throws Exception {
        String body = mvc.perform(post("/api/auth/login").contentType(MediaType.APPLICATION_JSON)
                        .content("{\"username\":\"" + user + "\",\"password\":\"" + pass + "\"}"))
                .andExpect(status().isOk()).andReturn().getResponse().getContentAsString();
        return "Bearer " + JsonPath.read(body, "$.token");
    }

    private String admin() throws Exception { return login("admin", "test-admin-pass"); }

    private void checkInFailsWith(RuntimeException ex) {
        doThrow(ex).when(parkingService).checkInVehicle(any(), any(), any(), any(), any(), any(), any(), any(),
                anyBoolean(), any());
    }

    private ResultActions checkIn(String token) throws Exception {
        return mvc.perform(post("/api/parking/check-in").header("Authorization", token)
                .param("plate", "34ERR101").param("street", "TEVFIK_BEY").param("zoneId", "1"));
    }

    private List<ErrorLog> stored(Class<?> type) {
        return errorLogs.findAll().stream().filter(e -> type.getName().equals(e.getExceptionClass())).toList();
    }

    /** Only thrown here, so other tests of the shared database cannot disturb the counts. */
    static class Bug extends IllegalStateException {
        Bug(String m) { super(m); }
    }

    @Test
    void unexpectedExceptionIs500WithoutTheInternalMessageAndIsStoredOnce() throws Exception {
        checkInFailsWith(new Bug("secret detail for 34ERR101 Key (current_plate)=(ABCD) already"));
        String token = admin();
        for (int i = 0; i < 3; i++) {
            checkIn(token).andExpect(status().isInternalServerError())
                    .andExpect(jsonPath("$.code").value("INTERNAL_ERROR"))
                    .andExpect(jsonPath("$.error").value("Beklenmeyen bir hata oluştu. Lütfen tekrar deneyin."))
                    .andExpect(content().string(not(containsString("secret"))));
        }
        List<ErrorLog> rows = stored(Bug.class);
        assertEquals(1, rows.size(), "three identical failures within a minute are one row");
        assertEquals("/api/parking/check-in", rows.get(0).getPath());
        assertFalse(rows.get(0).getMessage().contains("34ERR101"), rows.get(0).getMessage());
        assertFalse(rows.get(0).getMessage().contains("ABCD"), rows.get(0).getMessage());
    }

    @Test
    void transientLockFailuresAre503WithRetryAfterAndNotStored() throws Exception {
        String token = admin();
        long before = errorLogs.count();
        for (RuntimeException ex : List.of(
                new CannotAcquireLockException("deadlock detected"),
                // found only at commit: not in the DataAccessException family
                new TransactionSystemException("Could not commit", new RuntimeException(new SQLException("x", "40P01"))),
                new TransactionSystemException("Could not commit", new RuntimeException(new SQLException("x", "40001"))))) {
            checkInFailsWith(ex);
            checkIn(token).andExpect(status().isServiceUnavailable())
                    .andExpect(header().exists("Retry-After"))
                    .andExpect(jsonPath("$.code").value("SERVICE_UNAVAILABLE"));
        }
        assertEquals(before, errorLogs.count());
    }

    /** Whatever the database refuses in a check-in besides a duplicate plate or request id is our fault. */
    @Test
    void integrityFailureInACheckInIs500NotAConflict() throws Exception {
        String token = admin();
        for (String state : List.of("23502", "23503", "23505", "22001")) {
            checkInFailsWith(new org.springframework.dao.DataIntegrityViolationException("x", new SQLException("x", state)));
            checkIn(token).andExpect(status().isInternalServerError()).andExpect(jsonPath("$.code").value("INTERNAL_ERROR"));
        }
        mvc.perform(post("/api/parking/check-in").header("Authorization", token).param("plate", "34ERR303")
                        .param("street", "TEVFIK_BEY").param("side", "x".repeat(300)))
                .andExpect(status().isBadRequest()).andExpect(jsonPath("$.code").value("VALIDATION_ERROR"));
    }

    @Test
    void responseStatusExceptionKeepsItsStatus() throws Exception {
        checkInFailsWith(new ResponseStatusException(HttpStatus.GONE, "Artık yok"));
        checkIn(admin()).andExpect(status().isGone()).andExpect(jsonPath("$.error").value("Artık yok"));
    }

    @Test
    void callersMistakesStay400AndAreNotStored() throws Exception {
        String adm = admin();
        long before = errorLogs.count();
        for (String path : List.of("/api/parking/bi/income-summary", "/api/parking/bi/last-records")) {
            for (String bad : List.of("23.12.2026", "x", "", "2026-02-30", "+999999999-12-31")) {
                mvc.perform(get(path).header("Authorization", adm).param("start", "2026-01-01").param("end", bad))
                        .andExpect(status().isBadRequest())
                        .andExpect(jsonPath("$.code").value("BAD_REQUEST"));
            }
        }
        mvc.perform(get("/api/parking/history").header("Authorization", adm)
                .param("street", "TEVFIK_BEY").param("status", "NOPE")).andExpect(status().isBadRequest());
        for (String notRunaway : List.of("PAID", "ACTIVE", "CANCELLED")) {
            mvc.perform(get("/api/parking/history").header("Authorization", adm)
                            .param("street", "TEVFIK_BEY").param("status", notRunaway))
                    .andExpect(status().isBadRequest()).andExpect(jsonPath("$.code").value("BAD_REQUEST"));
        }
        mvc.perform(get("/api/admin/records/cancelled").header("Authorization", adm).param("page", "x"))
                .andExpect(status().isBadRequest());
        mvc.perform(put("/api/zones/999999/name").header("Authorization", adm)
                        .contentType(MediaType.APPLICATION_JSON).content("{\"zoneName\":\"x\"}"))
                .andExpect(status().isBadRequest()).andExpect(jsonPath("$.code").value("BAD_REQUEST"));
        assertEquals(before, errorLogs.count());
    }

    /** An entry must not be refused, or stuck in the queue, because of an absurd phone clock. */
    @Test
    void absurdClientEntryTimeFallsBackToTheServerClock(CapturedOutput output) throws Exception {
        mvc.perform(post("/api/parking/check-in").header("Authorization", admin())
                        .param("plate", "34ERR404").param("street", "TEVFIK_BEY").param("zoneId", "1")
                        .param("clientEntryTime", "saat\r\n2026 ERROR ikinci satir" + "z".repeat(500)))
                .andExpect(status().isOk());
        assertTrue(output.getAll().contains("Unparseable clientEntryTime 'saat__2026 ERROR ikinci satir"), "one line");
        assertFalse(output.getAll().contains("z".repeat(50)), "shortened");

        mvc.perform(post("/api/parking/check-in").header("Authorization", admin())
                        .param("plate", "34ERR202").param("street", "TEVFIK_BEY").param("zoneId", "1")
                        .param("clientEntryTime", "+999999999-12-31T23:59:59-18:00"))
                .andExpect(status().isOk());
    }

    /** Every write endpoint with an empty or wrong body: refused as the caller's mistake (4xx), never a 5xx. */
    @Test
    void noWriteEndpointAnswers500ToAnEmptyBody() throws Exception {
        String adm = admin();
        String dev = login("gelistirici", "test-developer-pass1");
        List<String> failures = new ArrayList<>();
        TreeSet<String> targets = new TreeSet<>();
        mappings.getHandlerMethods().forEach((info, method) -> {
            for (RequestMethod m : info.getMethodsCondition().getMethods()) {
                if (m == RequestMethod.POST || m == RequestMethod.PUT) {
                    for (String p : info.getPatternValues()) targets.add(m + " " + p);
                }
            }
        });
        for (String target : targets) {
            String path = target.substring(target.indexOf(' ') + 1);
            if (!path.startsWith("/api/") || path.equals("/api/auth/logout")) continue;
            for (String json : new String[]{"", "{}", "[]", "null", "{\"x\":1}", "\"x\""}) {
                var req = org.springframework.test.web.servlet.request.MockMvcRequestBuilders.request(
                        org.springframework.http.HttpMethod.valueOf(target.substring(0, target.indexOf(' '))),
                        path.replaceAll("\\{[^}]+}", "0"));
                req.header("Authorization", path.startsWith("/api/developer") ? dev : adm)
                        .contentType(MediaType.APPLICATION_JSON).content(json);
                int status = mvc.perform(req).andReturn().getResponse().getStatus();
                if (status >= 500) failures.add(status + " " + target + " " + json);
            }
        }
        assertTrue(targets.size() > 20, "endpoints were really found: " + targets.size());
        assertEquals(List.of(), failures);
    }

    /** Every GET endpoint, with no, garbage and out-of-range parameters: whatever it answers, it is not a 5xx. */
    @Test
    void noReadEndpointAnswers500ToGarbage() throws Exception {
        String adm = admin();
        String dev = login("gelistirici", "test-developer-pass1");
        String[] names = {"plate", "street", "status", "start", "end", "from", "to", "month", "page", "size", "limit",
                "zoneId", "userId", "since", "action", "username", "search", "q", "format", "id", "date", "days"};
        String[] values = {null, "", "x", "-1", "2147483647", "99999999999999999999", "+999999999-12-31", "%_\\", "34"};
        List<String> failures = new ArrayList<>();
        int calls = 0;
        TreeSet<String> paths = new TreeSet<>();
        mappings.getHandlerMethods().forEach((info, method) -> {
            if (info.getMethodsCondition().getMethods().contains(RequestMethod.GET)) paths.addAll(info.getPatternValues());
        });
        for (String path : paths) {
            if (!path.startsWith("/api/") || path.equals("/api/events")) continue; // the stream stays open
            String url = path.replaceAll("\\{[^}]+}", "0");
            String token = path.startsWith("/api/developer") ? dev : adm;
            for (String v : values) {
                var req = get(url).header("Authorization", token);
                if (v != null) for (String n : names) req.param(n, v);
                int status = mvc.perform(req).andReturn().getResponse().getStatus();
                calls++;
                if (status >= 500) failures.add(status + " " + path + " all=" + v);
            }
            // valid values and one bad paging value at a time, so validation does not stop before the query
            for (String[] pv : new String[][]{{"page", "2147483647"}, {"page", "-5"}, {"size", "0"}, {"size", "2147483647"}}) {
                int status = mvc.perform(get(url).header("Authorization", token)
                                .param("from", "2026-01-01").param("to", "2026-01-31").param("month", "2026-01")
                                .param("street", "TEVFIK_BEY").param("plate", "34ABC123").param(pv[0], pv[1]))
                        .andReturn().getResponse().getStatus();
                calls++;
                if (status >= 500) failures.add(status + " " + path + " " + pv[0] + "=" + pv[1]);
            }
        }
        assertTrue(calls > 300, "endpoints were really called: " + calls);
        assertEquals(List.of(), failures);
    }
}

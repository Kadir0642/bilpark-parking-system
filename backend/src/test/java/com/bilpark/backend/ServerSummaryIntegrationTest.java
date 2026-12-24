package com.bilpark.backend;

import com.bilpark.backend.model.ParkingRecord;
import com.bilpark.backend.model.ParkingStatus;
import com.bilpark.backend.model.PaymentMethod;
import com.bilpark.backend.model.Role;
import com.bilpark.backend.model.StreetLocation;
import com.bilpark.backend.model.User;
import com.bilpark.backend.repository.ParkingRecordRepository;
import com.bilpark.backend.repository.UserRepository;
import com.bilpark.backend.repository.ZoneRepository;
import com.jayway.jsonpath.JsonPath;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.webmvc.test.autoconfigure.AutoConfigureMockMvc;
import org.springframework.http.MediaType;
import org.springframework.security.crypto.password.PasswordEncoder;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;

import java.time.LocalDate;
import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;

import static org.hamcrest.Matchers.everyItem;
import static org.hamcrest.Matchers.is;
import static org.junit.jupiter.api.Assertions.*;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.*;

/** Money totals come from every record, whatever the row limit of the lists; the lists themselves are bounded. */
@SpringBootTest
@AutoConfigureMockMvc
@ActiveProfiles("test")
class ServerSummaryIntegrationTest {

    private static final String PASS = "Ozet-Test-1234";

    @Autowired MockMvc mvc;
    @Autowired ParkingRecordRepository records;
    @Autowired UserRepository users;
    @Autowired ZoneRepository zones;
    @Autowired PasswordEncoder encoder;

    private final List<ParkingRecord> made = new ArrayList<>();
    private final LocalDate today = LocalDate.now(com.bilpark.backend.config.ClockConfig.ZONE);

    @AfterEach
    void cleanUp() {
        records.deleteAll(made);
    }

    private String login(String user, String pass) throws Exception {
        String body = mvc.perform(post("/api/auth/login").contentType(MediaType.APPLICATION_JSON)
                        .content("{\"username\":\"" + user + "\",\"password\":\"" + pass + "\"}"))
                .andExpect(status().isOk()).andReturn().getResponse().getContentAsString();
        return "Bearer " + JsonPath.read(body, "$.token");
    }

    private String admin() throws Exception { return login("admin", "test-admin-pass"); }

    private User officer() {
        String name = "o_" + UUID.randomUUID().toString().substring(0, 12);
        return users.save(new User(name, encoder.encode(PASS), Role.OFFICER, zones.findById(1L).orElseThrow()));
    }

    private ParkingRecord record(User by, ParkingStatus status, PaymentMethod method, double fee, LocalDateTime exit) {
        return record("34OZ" + (1000 + made.size()), by, status, method, fee, exit);
    }

    private ParkingRecord record(String plate, User by, ParkingStatus status, PaymentMethod method, double fee,
                                 LocalDateTime exit) {
        ParkingRecord r = new ParkingRecord(plate, StreetLocation.CUMHURIYET, zones.findById(6L).orElse(null),
                "Merkez", "Bilecik", exit.minusHours(1));
        r.setExitTime(exit);
        r.setStatus(status);
        r.setPaymentMethod(method);
        r.setFee(fee);
        r.setDebtPaid(status != ParkingStatus.RUNAWAY);
        r.setCollectedBy(by);
        r.setCollectedByUsername(by != null ? by.getUsername() : null);
        ParkingRecord saved = records.save(r);
        made.add(saved);
        return saved;
    }

    @Test
    void officerSummaryCountsEveryRecordOfTodayAndNothingElse() throws Exception {
        User me = officer();
        User other = officer();
        LocalDateTime noon = today.atTime(12, 0);
        for (int i = 0; i < 70; i++) record(me, ParkingStatus.PAID, PaymentMethod.CASH, 10.10, noon.plusSeconds(i));
        for (int i = 0; i < 7; i++) record(me, ParkingStatus.PAID, PaymentMethod.POS, 0.7, noon);
        for (int i = 0; i < 3; i++) record(me, ParkingStatus.PAID, PaymentMethod.SUBSCRIPTION, 0, noon);
        record(me, ParkingStatus.PAID, null, 5, noon); // before stage 2: collected, method unknown
        record(me, ParkingStatus.RUNAWAY, null, 40.25, noon);
        record(me, ParkingStatus.RUNAWAY, null, 0, noon);
        // both ends of the day belong to it
        record(me, ParkingStatus.PAID, PaymentMethod.CASH, 1, today.atStartOfDay());
        record(me, ParkingStatus.PAID, PaymentMethod.CASH, 2, today.atTime(23, 59, 59));
        // none of these count
        record(me, ParkingStatus.PAID, PaymentMethod.CASH, 1000, today.atStartOfDay().minusSeconds(1));
        record(me, ParkingStatus.PAID, PaymentMethod.CASH, 1000, today.plusDays(1).atStartOfDay());
        record(me, ParkingStatus.CANCELLED, PaymentMethod.CASH, 1000, noon);
        record(other, ParkingStatus.PAID, PaymentMethod.CASH, 1000, noon);
        record(null, ParkingStatus.PAID, PaymentMethod.CASH, 1000, noon);

        String token = login(me.getUsername(), PASS);
        mvc.perform(get("/api/me/summary").header("Authorization", token))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.date").value(today.toString()))
                .andExpect(jsonPath("$.asOf").isNotEmpty())
                .andExpect(jsonPath("$.username").value(me.getUsername()))
                .andExpect(jsonPath("$.cash").value(710.0)) // 70 x 10.10 + 1 + 2, no floating point tail
                .andExpect(jsonPath("$.pos").value(4.9))
                .andExpect(jsonPath("$.collected").value(719.9))
                .andExpect(jsonPath("$.paidCount").value(83))
                .andExpect(jsonPath("$.subscriptionExits").value(3))
                .andExpect(jsonPath("$.runawayCount").value(2))
                .andExpect(jsonPath("$.runawayAmount").value(40.25));

        // what the screen could add up before: at most 50 rows
        String list = mvc.perform(get("/api/parking/history").header("Authorization", token).param("street", "CUMHURIYET"))
                .andReturn().getResponse().getContentAsString();
        assertEquals(50, (int) JsonPath.read(list, "$.length()"));
    }

    @Test
    void summaryIsZeroWithoutRecordsAndClosedToTheDeveloper() throws Exception {
        mvc.perform(get("/api/me/summary").header("Authorization", login(officer().getUsername(), PASS)))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.cash").value(0.0)).andExpect(jsonPath("$.paidCount").value(0))
                .andExpect(jsonPath("$.runawayAmount").value(0.0));
        mvc.perform(get("/api/me/summary").header("Authorization", login("gelistirici", "test-developer-pass1")))
                .andExpect(status().isForbidden());
        mvc.perform(get("/api/me/summary")).andExpect(status().isUnauthorized());
    }

    private String open(String token, String page, String size) throws Exception {
        return mvc.perform(get("/api/admin/runaways/open").header("Authorization", token)
                        .param("page", page).param("size", size))
                .andExpect(status().isOk()).andReturn().getResponse().getContentAsString();
    }

    @Test
    void openRunawayDebtCoversAllRecordsWithABoundedNewestFirstPage() throws Exception {
        String adm = admin();
        String before = open(adm, "0", "1");
        double debt = ((Number) JsonPath.read(before, "$.totalDebt")).doubleValue();
        int count = JsonPath.read(before, "$.totalElements");

        ParkingRecord old = record(null, ParkingStatus.RUNAWAY, null, 70.5, LocalDateTime.of(2026, 1, 5, 10, 0));
        for (int i = 0; i < 120; i++) {
            record(null, ParkingStatus.PAID, PaymentMethod.CASH, 10, today.atTime(12, 0).plusSeconds(i));
        }
        for (int i = 0; i < 4; i++) record(null, ParkingStatus.RUNAWAY, null, 0.1, LocalDateTime.of(2098, 1, 1, 10, i));
        record(null, ParkingStatus.CANCELLED, null, 500, today.atTime(12, 0));
        ParkingRecord settled = record(null, ParkingStatus.RUNAWAY, null, 500, today.atTime(12, 0));
        settled.setDebtPaid(true);
        records.save(settled);

        String body = open(adm, "0", "2");
        assertEquals(debt + 70.9, ((Number) JsonPath.read(body, "$.totalDebt")).doubleValue(), 0.0001);
        assertEquals(count + 5, (int) JsonPath.read(body, "$.totalElements"));
        assertEquals((count + 5 + 1) / 2, (int) JsonPath.read(body, "$.totalPages"));
        assertEquals(2, (int) JsonPath.read(body, "$.content.length()"));
        assertEquals("2098-01-01T10:03:00", JsonPath.read(body, "$.content[0].exitTime"));
        assertEquals("2098-01-01T10:02:00", JsonPath.read(body, "$.content[1].exitTime"));
        assertNotNull(JsonPath.read(body, "$.content[0].licensePlate"));

        // the January record is out of the panel's last-100 list but still in the debt list
        String last = mvc.perform(get("/api/parking/bi/last-records").header("Authorization", adm))
                .andReturn().getResponse().getContentAsString();
        assertEquals(0, JsonPath.<List<?>>read(last, "$[?(@.id==" + old.getId() + ")]").size());
        assertEquals(1, JsonPath.<List<?>>read(open(adm, "0", "200"), "$.content[?(@.id==" + old.getId() + ")]").size());

        // bad paging is pulled into range; a page after the end is empty but keeps the totals
        assertEquals(200, (int) JsonPath.read(open(adm, "-3", "100000"), "$.size"));
        String far = open(adm, "2147483647", "200");
        assertEquals(0, (int) JsonPath.read(far, "$.content.length()"));
        assertEquals(count + 5, (int) JsonPath.read(far, "$.totalElements"));
    }

    @Test
    void openRunawayDebtIsAdminOnly() throws Exception {
        mvc.perform(get("/api/admin/runaways/open")).andExpect(status().isUnauthorized());
        mvc.perform(get("/api/admin/runaways/open").header("Authorization", login("tevfik", "test-officer-pass")))
                .andExpect(status().isForbidden());
        mvc.perform(get("/api/admin/runaways/open").header("Authorization", login("gelistirici", "test-developer-pass1")))
                .andExpect(status().isForbidden());
    }

    @Test
    void historyStatusFilterReachesOlderRunawaysAndTheDefaultIsUnchanged() throws Exception {
        String token = login("tevfik", "test-officer-pass");
        ParkingRecord old = record(null, ParkingStatus.RUNAWAY, null, 30, LocalDateTime.of(2026, 1, 5, 10, 0));
        for (int i = 0; i < 60; i++) {
            record(null, ParkingStatus.PAID, PaymentMethod.CASH, 10, today.atTime(12, 0).plusSeconds(i));
        }
        String all = mvc.perform(get("/api/parking/history").header("Authorization", token).param("street", "CUMHURIYET"))
                .andExpect(status().isOk()).andReturn().getResponse().getContentAsString();
        assertEquals(50, (int) JsonPath.read(all, "$.length()"));
        assertEquals(0, JsonPath.<List<?>>read(all, "$[?(@.id==" + old.getId() + ")]").size());

        mvc.perform(get("/api/parking/history").header("Authorization", token)
                        .param("street", "CUMHURIYET").param("status", "RUNAWAY"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$[*].status", everyItem(is("RUNAWAY"))))
                .andExpect(jsonPath("$[?(@.id==" + old.getId() + ")]").isNotEmpty());
    }

    @Test
    void searchIsBoundedAndADatedListIsNot() throws Exception {
        String adm = admin();
        LocalDateTime day = LocalDateTime.of(2025, 3, 10, 12, 0);
        for (int i = 0; i < 230; i++) {
            record("06QZ" + (1000 + i), null, ParkingStatus.PAID, PaymentMethod.CASH, 1, day.plusSeconds(i));
        }
        String found = mvc.perform(get("/api/parking/history/search").header("Authorization", adm).param("plate", "06 qz"))
                .andExpect(status().isOk()).andReturn().getResponse().getContentAsString();
        assertEquals(200, (int) JsonPath.read(found, "$.length()"));
        assertEquals("06QZ1229", JsonPath.read(found, "$[0].licensePlate"));

        for (String tooShort : List.of("", "-", " - ", "0", "6 ")) {
            mvc.perform(get("/api/parking/history/search").header("Authorization", adm).param("plate", tooShort))
                    .andExpect(status().isNotFound()).andExpect(jsonPath("$.code").value("NOT_FOUND"));
        }

        String dated = mvc.perform(get("/api/parking/bi/last-records").header("Authorization", adm)
                        .param("start", "2025-03-10").param("end", "2025-03-10"))
                .andExpect(status().isOk()).andReturn().getResponse().getContentAsString();
        assertEquals(230, (int) JsonPath.read(dated, "$.length()"));
    }
}

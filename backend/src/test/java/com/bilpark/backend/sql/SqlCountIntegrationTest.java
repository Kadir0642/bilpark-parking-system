package com.bilpark.backend.sql;

import com.bilpark.backend.model.ParkSpot;
import com.bilpark.backend.model.ParkingRecord;
import com.bilpark.backend.model.ParkingStatus;
import com.bilpark.backend.model.PaymentMethod;
import com.bilpark.backend.model.Role;
import com.bilpark.backend.model.Shift;
import com.bilpark.backend.model.StreetLocation;
import com.bilpark.backend.model.User;
import com.bilpark.backend.model.Zone;
import com.bilpark.backend.repository.ParkSpotRepository;
import com.bilpark.backend.repository.ParkingRecordRepository;
import com.bilpark.backend.repository.ShiftRepository;
import com.bilpark.backend.repository.UserRepository;
import com.bilpark.backend.repository.ZoneRepository;
import com.jayway.jsonpath.JsonPath;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.webmvc.test.autoconfigure.AutoConfigureMockMvc;
import org.springframework.context.annotation.Import;
import org.springframework.http.MediaType;
import org.springframework.security.crypto.password.PasswordEncoder;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;

import java.time.LocalDateTime;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.stream.Stream;

import static org.junit.jupiter.api.Assertions.*;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/**
 * Statements per request, pinned: each one costs a network round trip (~20 ms) and holds a pool connection. A number
 * that grows with the rows is an N+1. When a pinned number changes on purpose, change it here and say why.
 */
@SpringBootTest(properties =
        "spring.datasource.url=jdbc:h2:mem:sql_count_test;DB_CLOSE_DELAY=-1;INIT=SET TIME ZONE 'Europe/Istanbul'")
@AutoConfigureMockMvc
@ActiveProfiles("test")
@Import(SqlRecorder.Config.class)
class SqlCountIntegrationTest {

    private static final String DEVICE = "sql-count-device";
    private static final int MANY = 24;

    @Autowired MockMvc mvc;
    @Autowired ParkSpotRepository spots;
    @Autowired ParkingRecordRepository records;
    @Autowired ShiftRepository shifts;
    @Autowired UserRepository users;
    @Autowired ZoneRepository zones;
    @Autowired PasswordEncoder encoder;

    private String admin;
    private String officer;
    private int plate = 1000;

    @BeforeEach
    void cleanStart() throws Exception {
        spots.deleteAll();
        records.deleteAll();
        shifts.deleteAll();
        admin = login("admin", "test-admin-pass");
        officer = login("tevfik", "test-officer-pass");
        // fills the user cache, so the numbers are those of a request in the middle of the day
        mvc.perform(get("/api/me").header("Authorization", admin)).andExpect(status().isOk());
        mvc.perform(get("/api/me").header("Authorization", officer)).andExpect(status().isOk());
    }

    private String login(String user, String pass) throws Exception {
        String body = mvc.perform(post("/api/auth/login").contentType(MediaType.APPLICATION_JSON)
                        .header("X-Device-Id", DEVICE)
                        .content("{\"username\":\"" + user + "\",\"password\":\"" + pass + "\"}"))
                .andExpect(status().isOk()).andReturn().getResponse().getContentAsString();
        return "Bearer " + JsonPath.read(body, "$.token");
    }

    private SqlRecorder.Recording call(MockHttpServletRequestBuilder request, String token) throws Exception {
        return SqlRecorder.record(() -> mvc.perform(request.header("Authorization", token)
                .header("X-Device-Id", DEVICE)).andExpect(status().isOk()));
    }

    /** n more rows of everything a list can show, spread over all zones. */
    private void addRows(int n) {
        List<Zone> all = zones.findAll();
        LocalDateTime now = LocalDateTime.now();
        for (int i = 0; i < n; i++) {
            Zone z = all.get(i % all.size());
            spots.save(new ParkSpot("06SC" + plate, z.getStreet(), "SMALL", "Merkez", "Bilecik", "LEFT", z));
            User u = users.save(new User("sc_" + UUID.randomUUID().toString().substring(0, 12), "x", Role.OFFICER, z));
            shifts.save(new Shift(u, z, "dev-" + plate, now.minusMinutes(30)));
            for (ParkingStatus s : List.of(ParkingStatus.PAID, ParkingStatus.RUNAWAY, ParkingStatus.CANCELLED)) {
                ParkingRecord r = new ParkingRecord("06SC" + plate, z.getStreet(), z, "Merkez", "Bilecik", now.minusHours(1));
                r.setExitTime(now.minusMinutes(5));
                r.setVehicleType("SMALL");
                r.setStatus(s);
                r.setDebtPaid(s != ParkingStatus.RUNAWAY);
                r.setPaymentMethod(s == ParkingStatus.RUNAWAY ? null : PaymentMethod.CASH);
                r.setFee(25.0);
                r.setCancelledAt(s == ParkingStatus.CANCELLED ? now : null);
                r.setCollectedBy(u);
                r.setCollectedByUsername(u.getUsername());
                r.setDeviceId("dev-" + plate);
                records.save(r);
            }
            plate++;
        }
    }

    private Map<String, SqlRecorder.Recording> readAll() throws Exception {
        String parked = spots.findAll().stream().filter(s -> s.getStreet() == StreetLocation.TEVFIK_BEY)
                .findFirst().orElseThrow().getCurrentPlate();
        Map<String, SqlRecorder.Recording> m = new LinkedHashMap<>();
        m.put("GET zones", call(get("/api/zones"), officer));
        m.put("GET parking/filter", call(get("/api/parking/filter").param("street", "TEVFIK_BEY"), officer));
        m.put("GET parking/spots", call(get("/api/parking/spots"), admin));
        m.put("GET parking/history", call(get("/api/parking/history").param("street", "TEVFIK_BEY"), officer));
        m.put("GET parking/history/search", call(get("/api/parking/history/search").param("plate", "06SC"), officer));
        m.put("GET parking/fee-preview", call(get("/api/parking/fee-preview").param("plate", parked), admin));
        m.put("GET parking/debt", call(get("/api/parking/debt").param("plate", parked), admin));
        m.put("GET bi/shifts", call(get("/api/parking/bi/shifts"), admin));
        m.put("GET bi/income-summary", call(get("/api/parking/bi/income-summary"), admin));
        m.put("GET bi/income-summary (period)", call(get("/api/parking/bi/income-summary")
                .param("start", "2020-01-01").param("end", "2099-12-31"), admin));
        m.put("GET bi/last-records", call(get("/api/parking/bi/last-records"), admin));
        m.put("GET admin/shifts", call(get("/api/admin/shifts"), admin));
        m.put("GET admin/runaways/open", call(get("/api/admin/runaways/open"), admin));
        m.put("GET admin/records/cancelled", call(get("/api/admin/records/cancelled"), admin));
        m.put("GET admin/users", call(get("/api/admin/users"), admin));
        m.put("GET me", call(get("/api/me"), officer));
        m.put("GET me/summary", call(get("/api/me/summary"), officer));
        return m;
    }

    /** Statements per read, whatever the number of rows. */
    private static final Map<String, Integer> READS = Map.ofEntries(
            Map.entry("GET zones", 1),
            Map.entry("GET parking/filter", 4),        // vehicles, their zones, subscriptions, debts
            Map.entry("GET parking/spots", 4),
            Map.entry("GET parking/history", 1),
            Map.entry("GET parking/history/search", 1),
            Map.entry("GET parking/fee-preview", 3),   // user, vehicle, subscription
            Map.entry("GET parking/debt", 2),
            Map.entry("GET bi/shifts", 2),             // shifts, revenue of all of them
            Map.entry("GET bi/income-summary", 1),
            Map.entry("GET bi/income-summary (period)", 1),
            Map.entry("GET bi/last-records", 1),
            Map.entry("GET admin/shifts", 1),
            Map.entry("GET admin/runaways/open", 2),
            Map.entry("GET admin/records/cancelled", 2),
            Map.entry("GET admin/users", 2),
            Map.entry("GET me", 1),
            Map.entry("GET me/summary", 1));

    @Test
    void readsCostTheSameHoweverManyRowsThereAre() throws Exception {
        addRows(1);
        Map<String, SqlRecorder.Recording> few = readAll();
        addRows(MANY);
        Map<String, SqlRecorder.Recording> many = readAll();

        many.forEach((name, r) -> System.out.println("SQLCOUNT | " + name + " | 1 row: " + few.get(name).count()
                + " | " + (MANY + 1) + " rows: " + r.count()));
        assertEquals(READS.keySet(), many.keySet());
        assertAll(READS.entrySet().stream().flatMap(e -> Stream.of(few, many).map(m -> () ->
                assertEquals(e.getValue(), m.get(e.getKey()).count(), e.getKey() + ": " + m.get(e.getKey())))));
    }

    /** The read-only check of writing requests is cached for a while; whether it was due is not what is measured. */
    private static void assertStatements(int expected, String name, SqlRecorder.Recording r) {
        System.out.println("SQLCOUNT | " + name + " | " + r.count());
        assertEquals(expected, r.count() - r.count("license_info"), name + ": " + r);
        assertEquals(1, r.commits() - (r.count("license_info") > 0 ? 1 : 0), name + ": " + r);
    }

    private SqlRecorder.Recording checkIn(String plate, String requestId, String token) throws Exception {
        return call(post("/api/parking/check-in").param("plate", plate).param("street", "TEVFIK_BEY")
                .param("zoneId", "1").param("checkInRequestId", requestId), token);
    }

    @Test
    void writesOfTheField() throws Exception {
        checkIn("34SC2000", UUID.randomUUID().toString(), officer); // fills the caches (vehicle types, license)
        addRows(MANY);

        String id = UUID.randomUUID().toString();
        SqlRecorder.Recording in = checkIn("34SC2001", id, officer);
        // user, request id, plate lock, open debt, subscription; vehicle, request id, audit row, event
        assertStatements(9, "check-in", in);
        assertEquals(1, in.count("from users"), "the audit row does not read the user again: " + in);
        assertEquals(1, in.count("from check_in_requests"), "no second look before the insert: " + in);
        assertStatements(5, "check-in, same request again", checkIn("34SC2001", id, officer));
        assertStatements(10, "check-in by an admin", checkIn("34SC2002", UUID.randomUUID().toString(), admin));

        // user, plate lock, zone, subscription; record, vehicle, audit row, event. The zone is not joined to the
        // locked row on purpose: FOR UPDATE would lock the zone too and check-outs of one zone would queue.
        assertStatements(8, "check-out", call(post("/api/parking/check-out").param("plate", "34SC2000"), officer));
        assertStatements(8, "runaway", call(post("/api/parking/runaway").param("plate", "34SC2001"), officer));

        SqlRecorder.Recording login = SqlRecorder.record(() -> login("tevfik", "test-officer-pass"));
        System.out.println("SQLCOUNT | login | " + login.count());
        assertEquals(8, login.count(), login.toString());
    }
}

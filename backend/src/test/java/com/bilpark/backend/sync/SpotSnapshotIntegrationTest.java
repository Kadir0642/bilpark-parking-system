package com.bilpark.backend.sync;

import com.bilpark.backend.model.ParkingRecord;
import com.bilpark.backend.model.ParkingStatus;
import com.bilpark.backend.model.StreetLocation;
import com.bilpark.backend.model.SyncEvent;
import com.bilpark.backend.model.SyncEventType;
import com.bilpark.backend.repository.ParkingRecordRepository;
import com.bilpark.backend.repository.SyncEventRepository;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.webmvc.test.autoconfigure.AutoConfigureMockMvc;
import org.springframework.http.MediaType;
import org.springframework.mock.web.MockHttpServletResponse;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;
import org.springframework.transaction.support.TransactionTemplate;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

import java.time.LocalDateTime;
import java.util.List;
import java.util.Map;
import java.util.Set;

import static org.junit.jupiter.api.Assertions.*;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;

/** Event payloads and the X-Sync-Version header: enough for a client to keep its list without reading it again. */
@SpringBootTest
@AutoConfigureMockMvc
@ActiveProfiles("test")
class SpotSnapshotIntegrationTest {

    @Autowired MockMvc mvc;
    @Autowired JsonMapper mapper;
    @Autowired SyncEventRepository events;
    @Autowired ParkingRecordRepository records;
    @Autowired SyncService sync;
    @Autowired TransactionTemplate tx;

    private String admin;

    private MockHttpServletResponse call(MockHttpServletRequestBuilder request) throws Exception {
        if (admin == null) {
            String body = mvc.perform(post("/api/auth/login").contentType(MediaType.APPLICATION_JSON)
                            .content("{\"username\":\"admin\",\"password\":\"test-admin-pass\"}"))
                    .andReturn().getResponse().getContentAsString();
            admin = "Bearer " + mapper.readTree(body).get("token").asString();
        }
        MockHttpServletResponse r = mvc.perform(request.header("Authorization", admin)).andReturn().getResponse();
        assertEquals(200, r.getStatus(), r.getContentAsString());
        return r;
    }

    private JsonNode json(MockHttpServletResponse r) throws Exception {
        return mapper.readTree(r.getContentAsString(java.nio.charset.StandardCharsets.UTF_8));
    }

    private JsonNode checkIn(String plate) throws Exception {
        return json(call(post("/api/parking/check-in").param("plate", plate)
                .param("street", "TEVFIK_BEY").param("zoneId", "1").param("side", "RIGHT")));
    }

    private JsonNode row(String url, String plate) throws Exception {
        for (JsonNode n : json(call(get(url)))) {
            if (plate.equals(n.get("currentPlate").asString())) return n;
        }
        return fail(plate + " not in " + url);
    }

    private JsonNode lastPayload(SyncEventType type) {
        SyncEvent e = events.findAll().stream().filter(x -> x.getType() == type)
                .reduce((a, b) -> b).orElseThrow();
        return mapper.readTree(e.getPayload());
    }

    @Test
    void enteredEventCarriesTheListRow() throws Exception {
        ParkingRecord r = new ParkingRecord("34SNP001", StreetLocation.TEVFIK_BEY, null, "Merkez", "Bilecik",
                LocalDateTime.now().minusDays(2));
        r.setExitTime(LocalDateTime.now().minusDays(1));
        r.setStatus(ParkingStatus.RUNAWAY);
        r.setFee(70.0);
        r.setDebtPaid(false);
        records.save(r);

        JsonNode response = checkIn("34SNP001");
        JsonNode p = lastPayload(SyncEventType.VEHICLE_ENTERED);
        JsonNode row = row("/api/parking/filter?street=TEVFIK_BEY", "34SNP001");
        assertEquals(row, p.get("spot"));
        assertEquals(row, row("/api/parking/spots", "34SNP001"));
        assertEquals(row, response);
        assertEquals(70.0, p.get("accumulatedDebt").asDouble());
        assertEquals(row.get("id"), p.get("spotId"));
        // the fields installed clients read
        assertTrue(p.propertyNames().containsAll(Set.of("plate", "vehicleType", "zoneId", "street", "side",
                "entryTime", "hasSubscription", "foreignPlate", "foreignCountryCode")));
        call(post("/api/parking/check-out").param("plate", "34SNP001"));
    }

    @Test
    void eventsThatRemoveAVehicleCarryItsRowId() throws Exception {
        long exited = checkIn("34SNP011").get("id").asLong();
        call(post("/api/parking/check-out").param("plate", "34SNP011"));
        JsonNode p = lastPayload(SyncEventType.VEHICLE_EXITED);
        assertEquals(exited, p.get("spotId").asLong());
        assertTrue(p.propertyNames().containsAll(
                Set.of("plate", "recordId", "zoneId", "street", "fee", "paymentMethod", "exitTime")));

        long runaway = checkIn("34SNP012").get("id").asLong();
        call(post("/api/parking/runaway").param("plate", "34SNP012"));
        p = lastPayload(SyncEventType.VEHICLE_RUNAWAY);
        assertEquals(runaway, p.get("spotId").asLong());
        assertTrue(p.propertyNames().containsAll(Set.of("plate", "recordId", "zoneId", "street", "debt", "exitTime")));

        long cancelled = checkIn("34SNP013").get("id").asLong();
        call(post("/api/parking/spots/cancel").param("plate", "34SNP013")
                .contentType(MediaType.APPLICATION_JSON).content("{\"reason\":\"yanlış giriş\"}"));
        p = lastPayload(SyncEventType.VEHICLE_CANCELLED);
        assertEquals(cancelled, p.get("spotId").asLong());
        assertTrue(p.propertyNames().containsAll(Set.of("plate", "recordId", "zoneId", "street")));
    }

    @Test
    void listsCarryTheVersionTheyReflect() throws Exception {
        checkIn("34SNP021");
        long latest = events.latestVersion();
        for (String url : List.of("/api/parking/filter?street=TEVFIK_BEY", "/api/parking/spots")) {
            assertEquals(String.valueOf(latest), call(get(url)).getHeader("X-Sync-Version"), url);
        }
        call(post("/api/parking/check-out").param("plate", "34SNP021"));
    }

    @Test
    void browsersMayReadTheVersionHeader() throws Exception {
        MockHttpServletResponse r = call(get("/api/parking/filter?street=TEVFIK_BEY").header("Origin", "https://panel.example"));
        assertTrue(String.join(",", r.getHeaders("Access-Control-Expose-Headers")).contains("X-Sync-Version"));
    }

    @Test
    void eventRowsAreRolledBackWithTheTransaction() {
        long before = events.count();
        tx.executeWithoutResult(s -> {
            sync.globalEvent(SyncEventType.LICENSE_UPDATED, Map.of("state", "x"));
            s.setRollbackOnly();
        });
        assertEquals(before, events.count());
    }

    @Test
    void cleanupKeepsTheNewestEventAndDeletesAPrefix() {
        tx.executeWithoutResult(s -> {
            sync.globalEvent(SyncEventType.LICENSE_UPDATED, Map.of("n", 1));
            sync.globalEvent(SyncEventType.LICENSE_UPDATED, Map.of("n", 2));
        });
        tx.executeWithoutResult(s -> events.findAll().forEach(e -> e.setCreatedAt(LocalDateTime.now().minusDays(8))));
        long latest = events.latestVersion();
        sync.cleanup();
        assertEquals(List.of(latest), events.findAll().stream().map(SyncEvent::getId).toList());
        assertTrue(sync.resetRequired(latest - 2, latest));
        assertFalse(sync.resetRequired(latest, latest));
    }
}

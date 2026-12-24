package com.bilpark.backend.controller;

import com.bilpark.backend.common.ServerSignals;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RestController;

import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.LinkedHashMap;
import java.util.Map;

/**
 * Keep-alive endpoint. Point UptimeRobot / Render health checks at /api/health instead of
 * /api/parking/spots. It deliberately never touches the database (no repository, DataSource or JPA),
 * so pings keep the app awake without keeping the (serverless) database awake.
 * The keyword monitor looks for "status":"UP": keep that text. The other fields are hints from memory.
 */
@RestController
public class HealthController {

    private final ServerSignals signals;

    public HealthController(ServerSignals signals) {
        this.signals = signals;
    }

    @GetMapping("/api/health")
    public Map<String, Object> health() {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("status", "UP");
        m.put("time", Instant.now().toString());
        ServerSignals.DbOutcome db = signals.lastDb();
        if (db != null) {
            m.put("lastDb", db.ok() ? "OK" : "FAILED");
            m.put("lastDbAt", db.at().truncatedTo(ChronoUnit.SECONDS).toString());
        }
        m.put("recent5xx", signals.recentServerErrors());
        return m;
    }
}

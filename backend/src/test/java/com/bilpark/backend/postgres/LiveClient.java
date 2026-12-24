package com.bilpark.backend.postgres;

import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

import java.io.BufferedReader;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.TimeUnit;
import java.util.function.Consumer;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.fail;

/** A phone on real HTTP that follows /api/events with the rule of the installed app: version <= cursor is dropped. */
final class LiveClient implements AutoCloseable {

    private final HttpClient http = HttpClient.newHttpClient();
    private final String base;
    private final String token;
    private final JsonMapper mapper;

    private long cursor;
    private final List<JsonNode> applied = new ArrayList<>();
    private final List<Long> dropped = new ArrayList<>();
    private InputStream stream;
    private volatile Consumer<JsonNode> listener = e -> { };

    private LiveClient(String base, String token, JsonMapper mapper) {
        this.base = base;
        this.token = token;
        this.mapper = mapper;
    }

    static LiveClient officer(int port, JsonMapper mapper) throws Exception {
        String base = "http://localhost:" + port + "/api";
        String body = HttpClient.newHttpClient().send(HttpRequest.newBuilder(URI.create(base + "/auth/login"))
                        .header("Content-Type", "application/json")
                        .POST(HttpRequest.BodyPublishers.ofString(
                                "{\"username\":\"tevfik\",\"password\":\"test-officer-pass\"}")).build(),
                HttpResponse.BodyHandlers.ofString()).body();
        return new LiveClient(base, mapper.readTree(body).get("token").asString(), mapper);
    }

    /** Called on the reader thread for every applied event; set before connect(). */
    void onApplied(Consumer<JsonNode> listener) {
        this.listener = listener;
    }

    HttpResponse<String> get(String path) throws Exception {
        return http.send(HttpRequest.newBuilder(URI.create(base + path)).header("Authorization", "Bearer " + token)
                .GET().build(), HttpResponse.BodyHandlers.ofString());
    }

    void connect(long since) throws Exception {
        cursor = since;
        HttpResponse<InputStream> r = http.sendAsync(
                HttpRequest.newBuilder(URI.create(base + "/events?since=" + since))
                        .header("Authorization", "Bearer " + token).header("Accept", "text/event-stream").GET().build(),
                HttpResponse.BodyHandlers.ofInputStream()).get(20, TimeUnit.SECONDS);
        assertEquals(200, r.statusCode());
        stream = r.body();
        Thread reader = new Thread(this::read, "live-client");
        reader.setDaemon(true);
        reader.start();
    }

    private void read() {
        try (BufferedReader br = new BufferedReader(new InputStreamReader(stream, StandardCharsets.UTF_8))) {
            String line;
            while ((line = br.readLine()) != null) {
                if (!line.startsWith("data:")) continue;
                JsonNode e = mapper.readTree(line.substring(5));
                if (e.get("type") != null) onEvent(e);
            }
        } catch (Exception ignored) {
            // closed by the test
        }
    }

    private synchronized void onEvent(JsonNode e) {
        long v = e.get("version").asLong();
        if (v <= cursor) {
            dropped.add(v);
        } else {
            cursor = v;
            applied.add(e);
            listener.accept(e);
        }
        notifyAll();
    }

    synchronized List<Long> dropped() {
        return List.copyOf(dropped);
    }

    synchronized List<JsonNode> applied() {
        return List.copyOf(applied);
    }

    /** Waits until an event with this plate has been applied. */
    synchronized void awaitApplied(String plate) throws InterruptedException {
        long end = System.currentTimeMillis() + 10_000;
        while (applied.stream().noneMatch(e -> plate.equals(e.get("payload").path("plate").asString()))) {
            long left = end - System.currentTimeMillis();
            if (left <= 0) fail(plate + " never applied; dropped versions: " + dropped + ", cursor " + cursor);
            wait(left);
        }
    }

    @Override
    public void close() throws Exception {
        if (stream != null) stream.close();
    }
}

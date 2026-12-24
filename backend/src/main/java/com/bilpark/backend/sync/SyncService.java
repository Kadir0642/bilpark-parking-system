package com.bilpark.backend.sync;

import com.bilpark.backend.model.Role;
import com.bilpark.backend.model.StreetLocation;
import com.bilpark.backend.model.SyncEvent;
import com.bilpark.backend.model.SyncEventType;
import com.bilpark.backend.model.SyncScope;
import com.bilpark.backend.repository.SyncEventRepository;
import jakarta.annotation.PreDestroy;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.context.event.ContextClosedEvent;
import org.springframework.context.event.EventListener;
import org.springframework.data.domain.PageRequest;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Service;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.transaction.support.TransactionSynchronization;
import org.springframework.transaction.support.TransactionSynchronizationManager;
import org.springframework.transaction.support.TransactionTemplate;
import org.springframework.web.servlet.mvc.method.annotation.SseEmitter;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

import java.time.Clock;
import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * The event log behind live sync. Events are collected while the business transaction runs and written as its last
 * step ({@link EventLogWriter}: ids follow commit order), so an event exists exactly when its data does. After the
 * commit the writing request only wakes {@link SseHub}, which sends to the connected clients on its own threads.
 * Contract for clients: docs/api-canli-senkron.md.
 */
@Service
public class SyncService implements ChangePublisher {

    private static final Logger log = LoggerFactory.getLogger(SyncService.class);

    public static final int MAX_EVENTS = 500;
    public static final long EMITTER_TIMEOUT_MS = 30L * 60 * 1000;
    private static final int MAX_BATCHES = 20;
    private static final int RETENTION_DAYS = 7;

    /** A page of visible events. */
    public record Page(List<SyncEvent> events, boolean hasMore) {}

    /** What a client that has everything up to "since" is missing; version is the latest one at that moment. */
    public record CatchUp(long version, boolean resetRequired, Page page) {}

    private final SyncEventRepository repository;
    private final EventLogWriter writer;
    private final TransactionTemplate tx;
    private final JsonMapper mapper;
    private final Clock clock;
    private final SseHub hub;

    public SyncService(SyncEventRepository repository, EventLogWriter writer, PlatformTransactionManager txManager,
                       JsonMapper mapper, Clock clock) {
        this.repository = repository;
        this.writer = writer;
        this.tx = new TransactionTemplate(txManager);
        this.mapper = mapper;
        this.clock = clock;
        this.hub = new SseHub(new SseHub.EventSource() {
            @Override
            public List<SyncEvent> after(long version) {
                return repository.findAfter(version, PageRequest.of(0, SseHub.BATCH));
            }

            @Override
            public SseClient.Frame frame(SyncEvent e) {
                return SyncService.this.frame(e);
            }

            @Override
            public SyncViewer viewerAfter(SyncEvent e, SyncViewer viewer) {
                return SyncService.this.viewerAfter(e, viewer);
            }
        });
    }

    // ---- publishing -------------------------------------------------------------------------

    @Override
    public void zoneEvent(SyncEventType type, Long zoneId, StreetLocation street, Map<String, Object> payload) {
        publish(type, SyncScope.ZONE, zoneId, street != null ? street.name() : null, null, payload);
    }

    @Override
    public void globalEvent(SyncEventType type, Map<String, Object> payload) {
        publish(type, SyncScope.GLOBAL, null, null, null, payload);
    }

    @Override
    public void userEvent(SyncEventType type, Long targetUserId, Map<String, Object> payload) {
        publish(type, SyncScope.USER, null, null, targetUserId, payload);
    }

    /** USER scope aimed at a user id nobody has: only ADMIN viewers (who see every event) receive it. */
    @Override
    public void adminEvent(SyncEventType type, Map<String, Object> payload) {
        publish(type, SyncScope.USER, null, null, -1L, payload);
    }

    private void publish(SyncEventType type, SyncScope scope, Long zoneId, String street, Long userId,
                         Map<String, Object> payload) {
        SyncEvent e = new SyncEvent();
        e.setType(type);
        e.setScope(scope);
        e.setZoneId(zoneId);
        e.setStreet(street);
        e.setTargetUserId(userId);
        e.setPayload(mapper.writeValueAsString(payload != null ? payload : Map.of()));
        e.setCreatedAt(LocalDateTime.now(clock));
        if (inTransaction()) {
            outbox().add(e);
        } else {
            tx.executeWithoutResult(s -> outbox().add(e));
        }
    }

    /** After the surrounding transaction commits, ends every stream of this user (its events are sent first). */
    public void closeUserStreams(Long userId) {
        if (inTransaction()) {
            outbox().closeUser(userId);
        } else {
            hub.closeUser(userId);
        }
    }

    private static boolean inTransaction() {
        return TransactionSynchronizationManager.isActualTransactionActive()
                && TransactionSynchronizationManager.isSynchronizationActive();
    }

    /** The outbox of the current transaction. Found among its synchronizations, so REQUIRES_NEW gets its own. */
    private Outbox outbox() {
        for (TransactionSynchronization s : TransactionSynchronizationManager.getSynchronizations()) {
            if (s instanceof Outbox o) return o;
        }
        Outbox o = new Outbox();
        TransactionSynchronizationManager.registerSynchronization(o);
        return o;
    }

    /** Events of one transaction: written right before its commit, announced after it. */
    private final class Outbox implements TransactionSynchronization {
        private final List<SyncEvent> events = new ArrayList<>();
        private final List<Long> usersToClose = new ArrayList<>();
        private boolean written;

        void add(SyncEvent e) {
            events.add(e);
            if (written) write(); // published by another beforeCommit callback
        }

        void closeUser(Long userId) {
            usersToClose.add(userId);
        }

        @Override
        public void beforeCommit(boolean readOnly) {
            write();
        }

        private void write() {
            written = true;
            if (events.isEmpty()) return;
            // Business rows first: the lock behind append() must be the last one this transaction asks for
            repository.flush();
            writer.append(events);
            events.clear();
        }

        // Not afterCommit: that one is skipped when another callback fails or the commit outcome is unknown
        @Override
        public void afterCompletion(int status) {
            if (status == STATUS_ROLLED_BACK) return;
            usersToClose.forEach(hub::closeUser);
            hub.wake();
            if (status == STATUS_UNKNOWN) hub.checkLater();
        }
    }

    // ---- visibility -------------------------------------------------------------------------

    public static boolean isVisible(SyncEvent e, SyncViewer v) {
        if (v.role() == Role.ADMIN) return true;
        SyncScope scope = e.getScope();
        if (scope == SyncScope.GLOBAL) return true;
        if (scope == SyncScope.USER) return v.userId() != null && v.userId().equals(e.getTargetUserId());
        if (v.zoneId() == null) return false; // officer without a zone sees only GLOBAL / own USER events
        if (e.getZoneId() != null) return e.getZoneId().equals(v.zoneId());
        return e.getStreet() != null && e.getStreet().equals(v.street());
    }

    // ---- versions & queries -----------------------------------------------------------------

    /** Latest version. Every event up to it is committed: ids follow commit order. */
    public long latestVersionFromDb() {
        return repository.latestVersion();
    }

    /** True when the client cannot catch up from since (older than retained events, or newer than the DB). */
    public boolean resetRequired(long since, long latest) {
        if (since == latest) return false;
        if (since > latest) return true;
        Long oldest = repository.findFirstByOrderByIdAsc().map(SyncEvent::getId).orElse(null);
        return oldest != null && since < oldest - 1;
    }

    /** What the viewer missed after since. The version is read before the events, so none can fall between them. */
    public CatchUp catchUp(long since, SyncViewer viewer) {
        long latest = latestVersionFromDb();
        if (resetRequired(since, latest)) return new CatchUp(latest, true, new Page(List.of(), false));
        if (since == latest) return new CatchUp(latest, false, new Page(List.of(), false));
        return new CatchUp(latest, false, visibleAfter(since, viewer));
    }

    /** Visible events after the version, oldest first, at most 500. */
    public Page visibleAfter(long since, SyncViewer viewer) {
        List<SyncEvent> out = new ArrayList<>();
        long cursor = since;
        for (int batch = 0; batch < MAX_BATCHES; batch++) {
            List<SyncEvent> rows = repository.findAfter(cursor, PageRequest.of(0, MAX_EVENTS));
            for (int i = 0; i < rows.size(); i++) {
                SyncEvent e = rows.get(i);
                if (!isVisible(e, viewer)) continue;
                out.add(e);
                if (out.size() == MAX_EVENTS) {
                    return new Page(out, i < rows.size() - 1 || rows.size() == MAX_EVENTS);
                }
            }
            if (rows.size() < MAX_EVENTS) return new Page(out, false);
            cursor = rows.get(rows.size() - 1).getId();
        }
        return new Page(out, true);
    }

    public Map<String, Object> toMap(SyncEvent e) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("version", e.getId());
        m.put("type", e.getType().name());
        m.put("scope", e.getScope().name());
        m.put("zoneId", e.getZoneId());
        m.put("street", e.getStreet());
        if (e.getTargetUserId() != null) m.put("targetUserId", e.getTargetUserId());
        m.put("at", e.getCreatedAt() != null ? e.getCreatedAt().toString() : null);
        JsonNode payload;
        try {
            payload = e.getPayload() != null ? mapper.readTree(e.getPayload()) : mapper.createObjectNode();
        } catch (RuntimeException ex) {
            payload = mapper.createObjectNode();
        }
        m.put("payload", payload);
        return m;
    }

    String eventJson(SyncEvent e) {
        return mapper.writeValueAsString(toMap(e));
    }

    private SseClient.Frame frame(SyncEvent e) {
        return new SseClient.Frame(e.getId(), e.getType().name(), eventJson(e));
    }

    /** USER_UPDATED may bring another role or zone: from then on the open stream follows the new one. */
    private SyncViewer viewerAfter(SyncEvent e, SyncViewer v) {
        if (e.getType() != SyncEventType.USER_UPDATED || v.userId() == null
                || !v.userId().equals(e.getTargetUserId())) return v;
        JsonNode p = mapper.readTree(e.getPayload());
        JsonNode zone = p.path("zoneId");
        JsonNode street = p.path("street");
        return new SyncViewer(v.userId(), Role.valueOf(p.path("role").asString()),
                zone.isNumber() ? zone.asLong() : null, street.isString() ? street.asString() : null);
    }

    // ---- SSE clients ------------------------------------------------------------------------

    /**
     * Opens a stream: HELLO, then the missed events when since != null (RESET when they cannot be replayed), then
     * live events. The client is registered before the database is read, so an event is either in the replay or
     * piles up at the client meanwhile. No lock is held during the reads.
     */
    public SseEmitter connect(SyncViewer viewer, Long since) {
        return connect(viewer, since, new SseEmitter(EMITTER_TIMEOUT_MS));
    }

    SseEmitter connect(SyncViewer viewer, Long since, SseEmitter emitter) {
        SseClient client = hub.register(viewer, emitter);
        try {
            CatchUp missed = since != null ? catchUp(since, viewer)
                    : new CatchUp(latestVersionFromDb(), false, new Page(List.of(), false));
            long latest = missed.version();
            hub.startFrom(latest);

            List<SseClient.Frame> opening = new ArrayList<>();
            Map<String, Object> hello = new LinkedHashMap<>();
            hello.put("version", latest);
            hello.put("userId", viewer.userId());
            hello.put("role", viewer.role().name());
            hello.put("zoneId", viewer.zoneId());
            opening.add(new SseClient.Frame(0, "HELLO", mapper.writeValueAsString(hello)));

            long covered = latest;
            long newestVisible = latest;
            if (missed.resetRequired() || missed.page().hasMore()) {
                opening.add(new SseClient.Frame(0, "RESET", "{\"version\":" + latest + "}"));
            } else if (since != null) {
                newestVisible = since;
                for (SyncEvent e : missed.page().events()) {
                    opening.add(frame(e));
                    newestVisible = e.getId();
                }
                covered = Math.max(latest, newestVisible);
            }
            client.start(opening, covered, newestVisible);
        } catch (RuntimeException | Error ex) {
            client.gone(); // the web layer never gets this emitter, so nobody else would remove it
            throw ex;
        }
        return emitter;
    }

    // Runs before the web server's graceful shutdown, which would otherwise wait for every open stream
    @EventListener(ContextClosedEvent.class)
    public void closeAllStreams() {
        hub.stop();
    }

    @PreDestroy
    void stopThreads() {
        hub.shutdown();
    }

    public int connectedCount() {
        return hub.size();
    }

    /** Ids of the users that currently hold an open stream (developer monitoring). */
    public Set<Long> connectedUserIds() {
        Set<Long> ids = new HashSet<>();
        for (SseClient c : hub.clients()) {
            if (c.viewer.userId() != null) ids.add(c.viewer.userId());
        }
        return ids;
    }

    // ---- scheduled jobs ---------------------------------------------------------------------

    /**
     * Keeps proxies / mobile connections alive and tells each client the newest version it can see, so events of
     * other zones cause no catch-up request. No database access.
     */
    @Scheduled(fixedRate = 25000)
    public void heartbeat() {
        hub.heartbeat(LocalDateTime.now(clock).toString());
    }

    /**
     * Once a day: drop events older than the retention window. Always a prefix of the ids (a client behind it gets
     * RESET) and never the newest event, so the latest version does not fall back to 0 after a quiet week.
     */
    @Scheduled(cron = "0 5 1 * * *")
    @Transactional
    public void cleanup() {
        long keepFrom = repository.findFirstByCreatedAtGreaterThanEqualOrderByIdAsc(
                        LocalDateTime.now(clock).minusDays(RETENTION_DAYS))
                .map(SyncEvent::getId).orElseGet(repository::latestVersion);
        int n = repository.deleteBefore(keepFrom);
        log.info("sync_events temizlendi: {} kayıt silindi", n);
    }
}

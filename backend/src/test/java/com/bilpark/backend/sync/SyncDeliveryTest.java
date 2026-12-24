package com.bilpark.backend.sync;

import com.bilpark.backend.model.Role;
import com.bilpark.backend.model.StreetLocation;
import com.bilpark.backend.model.SyncEvent;
import com.bilpark.backend.model.SyncEventType;
import com.bilpark.backend.repository.SyncEventRepository;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.Timeout;
import org.springframework.data.domain.Pageable;
import org.springframework.transaction.TransactionDefinition;
import org.springframework.transaction.support.AbstractPlatformTransactionManager;
import org.springframework.transaction.support.DefaultTransactionStatus;
import org.springframework.transaction.support.TransactionTemplate;
import org.springframework.web.servlet.mvc.method.annotation.SseEmitter;
import tools.jackson.databind.json.JsonMapper;

import java.io.IOException;
import java.time.Clock;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.function.BooleanSupplier;
import java.util.stream.Collectors;

import static org.junit.jupiter.api.Assertions.*;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyList;
import static org.mockito.ArgumentMatchers.anyLong;
import static org.mockito.Mockito.doAnswer;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.when;

/** Delivery to the clients over an in-memory event log: order, isolation of slow clients, leaks, heartbeat, closing. */
@Timeout(30)
class SyncDeliveryTest {

    private static final SyncViewer OFFICER_1 = new SyncViewer(7L, Role.OFFICER, 1L, "TEVFIK_BEY");
    private static final SyncViewer OFFICER_2 = new SyncViewer(8L, Role.OFFICER, 2L, "TEVFIK_BEY");
    private static final SyncViewer ADMIN = new SyncViewer(1L, Role.ADMIN, null, null);

    /** Runs the synchronizations like the real one; commit and rollback have nothing to do. */
    private static final class NoDatabase extends AbstractPlatformTransactionManager {
        @Override protected Object doGetTransaction() { return new Object(); }
        @Override protected void doBegin(Object tx, TransactionDefinition d) { }
        @Override protected void doCommit(DefaultTransactionStatus s) { }
        @Override protected void doRollback(DefaultTransactionStatus s) { }
    }

    /** Records "NAME version" per frame; can block like a socket whose buffer is full. */
    private static final class FakeEmitter extends SseEmitter {
        final List<String> frames = new ArrayList<>();
        final CountDownLatch blockedInSend = new CountDownLatch(1);
        volatile CountDownLatch gate;
        volatile boolean completed;

        @Override
        public void send(SseEventBuilder b) throws IOException {
            CountDownLatch g = gate;
            if (g != null) {
                blockedInSend.countDown();
                try {
                    g.await();
                } catch (InterruptedException e) {
                    throw new IOException(e);
                }
            }
            String text = b.build().stream().map(d -> String.valueOf(d.getData())).collect(Collectors.joining());
            String name = text.replaceAll("(?s).*event:(\\w+).*", "$1");
            String version = text.replaceAll("(?s).*?\"version\":(\\d+).*", "$1");
            synchronized (frames) {
                frames.add(name + " " + version);
            }
        }

        @Override public void complete() { completed = true; }
        @Override public void completeWithError(Throwable ex) { completed = true; }

        List<String> frames() {
            synchronized (frames) {
                return List.copyOf(frames);
            }
        }
    }

    private final List<SyncEvent> log = new ArrayList<>(); // guarded by itself
    private final AtomicInteger dispatchReads = new AtomicInteger();
    private volatile RuntimeException readFailure;
    private volatile Runnable duringVersionRead = () -> { };
    private final TransactionTemplate tx = new TransactionTemplate(new NoDatabase());
    private SyncService sync;

    @BeforeEach
    void setUp() {
        SyncEventRepository repository = mock(SyncEventRepository.class);
        when(repository.latestVersion()).thenAnswer(i -> {
            if (readFailure != null) throw readFailure;
            long v;
            synchronized (log) {
                v = log.size();
            }
            duringVersionRead.run();
            return v;
        });
        when(repository.findFirstByOrderByIdAsc()).thenAnswer(i -> {
            synchronized (log) {
                return log.isEmpty() ? Optional.empty() : Optional.of(log.get(0));
            }
        });
        when(repository.findAfter(anyLong(), any(Pageable.class))).thenAnswer(i -> {
            dispatchReads.incrementAndGet();
            if (readFailure != null) throw readFailure;
            long since = i.getArgument(0);
            int size = i.<Pageable>getArgument(1).getPageSize();
            synchronized (log) {
                return log.stream().filter(e -> e.getId() > since).limit(size).toList();
            }
        });
        EventLogWriter writer = mock(EventLogWriter.class);
        doAnswer(i -> {
            synchronized (log) {
                for (SyncEvent e : i.<List<SyncEvent>>getArgument(0)) {
                    e.setId(log.size() + 1L);
                    log.add(e);
                }
            }
            return null;
        }).when(writer).append(anyList());
        sync = new SyncService(repository, writer, new NoDatabase(), JsonMapper.builder().build(), Clock.systemDefaultZone());
    }

    @AfterEach
    void tearDown() {
        sync.stopThreads();
    }

    private void enter(long zoneId) {
        sync.zoneEvent(SyncEventType.VEHICLE_ENTERED, zoneId, StreetLocation.TEVFIK_BEY, Map.of("plate", "34A1"));
    }

    private FakeEmitter open(SyncViewer viewer, Long since) {
        FakeEmitter e = new FakeEmitter();
        sync.connect(viewer, since, e);
        return e;
    }

    private static void await(BooleanSupplier condition, java.util.function.Supplier<Object> state) throws InterruptedException {
        long end = System.nanoTime() + TimeUnit.SECONDS.toNanos(10);
        while (!condition.getAsBoolean()) {
            if (System.nanoTime() > end) fail("timeout, state: " + state.get());
            Thread.sleep(5);
        }
    }

    private static void awaitFrames(FakeEmitter e, List<String> expected) throws InterruptedException {
        await(() -> e.frames().size() >= expected.size(), e::frames);
        assertEquals(expected, e.frames());
    }

    @Test
    void replayThenLiveEventsInOrderWithoutGapsOrRepeats() throws Exception {
        enter(1);
        enter(2);
        enter(1);
        FakeEmitter e = open(OFFICER_1, 1L);
        for (int i = 0; i < 3; i++) enter(1);
        awaitFrames(e, List.of("HELLO 3", "VEHICLE_ENTERED 3", "VEHICLE_ENTERED 4", "VEHICLE_ENTERED 5", "VEHICLE_ENTERED 6"));
    }

    @Test
    void eventsCommittedWhileConnectReadsAreDeliveredOnceAfterHello() throws Exception {
        FakeEmitter other = open(ADMIN, null); // keeps the dispatcher busy
        AtomicInteger once = new AtomicInteger();
        duringVersionRead = () -> {
            if (once.getAndIncrement() > 0) return;
            enter(1);
            enter(1);
            try {
                await(() -> other.frames().contains("VEHICLE_ENTERED 2"), other::frames); // already dispatched
            } catch (InterruptedException ex) {
                throw new IllegalStateException(ex);
            }
        };
        FakeEmitter e = open(OFFICER_1, 0L);
        enter(1);
        awaitFrames(e, List.of("HELLO 0", "VEHICLE_ENTERED 1", "VEHICLE_ENTERED 2", "VEHICLE_ENTERED 3"));
    }

    @Test
    void failedConnectLeavesNoClientBehind() {
        readFailure = new IllegalStateException("no connection");
        assertThrows(IllegalStateException.class, () -> open(OFFICER_1, 0L));
        assertThrows(IllegalStateException.class, () -> open(OFFICER_1, null));
        assertEquals(0, sync.connectedCount());
        assertTrue(sync.connectedUserIds().isEmpty());
    }

    @Test
    void slowClientDelaysNeitherTheWriterNorTheOthers() throws Exception {
        FakeEmitter slow = new FakeEmitter();
        slow.gate = new CountDownLatch(1);
        sync.connect(OFFICER_1, null, slow);
        assertTrue(slow.blockedInSend.await(10, TimeUnit.SECONDS));
        FakeEmitter fast = open(ADMIN, null);

        long start = System.nanoTime();
        for (int i = 0; i < 50; i++) enter(1);
        long writeMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - start);
        await(() -> fast.frames().size() == 51, fast::frames);
        sync.heartbeat(); // must not wait either
        assertTrue(slow.frames().isEmpty());
        assertTrue(writeMs < 5000, "50 writes took " + writeMs + " ms");

        slow.gate.countDown();
        await(() -> slow.frames().size() == 51, slow::frames);
        assertEquals("VEHICLE_ENTERED 50", slow.frames().get(50));
    }

    @Test
    void clientThatFallsTooFarBehindIsDroppedInsteadOfQueuedForever() throws Exception {
        FakeEmitter dead = new FakeEmitter();
        dead.gate = new CountDownLatch(1);
        sync.connect(OFFICER_1, null, dead);
        assertTrue(dead.blockedInSend.await(10, TimeUnit.SECONDS));
        FakeEmitter fast = open(ADMIN, null);
        int n = SseClient.MAX_QUEUED + 100;
        for (int i = 0; i < n; i++) enter(1);
        await(() -> fast.frames().size() == n + 1, () -> fast.frames().size());
        assertEquals(1, sync.connectedCount());

        dead.gate.countDown();
        await(() -> dead.completed, dead::frames);
        assertEquals(1, dead.frames().size(), "only the frame that was being written");
        // it reconnects with its last version; more than one replay page means RESET
        awaitFrames(open(OFFICER_1, 0L), List.of("HELLO " + n, "RESET " + n));
    }

    @Test
    void rolledBackTransactionPublishesNothing() throws Exception {
        FakeEmitter e = open(ADMIN, null);
        tx.executeWithoutResult(s -> {
            enter(1);
            sync.closeUserStreams(1L);
            s.setRollbackOnly();
        });
        enter(1);
        awaitFrames(e, List.of("HELLO 0", "VEHICLE_ENTERED 1"));
        assertFalse(e.completed);
    }

    @Test
    void heartbeatCarriesTheNewestVersionTheClientCanSee() throws Exception {
        FakeEmitter e = open(OFFICER_1, 0L);
        FakeEmitter all = open(ADMIN, 0L);
        enter(1);
        enter(2);
        await(() -> all.frames().contains("VEHICLE_ENTERED 2"), all::frames);
        await(() -> e.frames().size() == 2, e::frames);
        // a heartbeat is skipped while another frame is on its way
        await(() -> {
            sync.heartbeat();
            return e.frames().contains("HEARTBEAT 1") && all.frames().contains("HEARTBEAT 2");
        }, e::frames);
        assertFalse(e.frames().contains("HEARTBEAT 2"), "an event of zone 2 must not cause a catch-up in zone 1");
    }

    @Test
    void heartbeatOfAClientWithoutSinceStartsAtTheLatestVersion() throws Exception {
        enter(2);
        FakeEmitter e = open(OFFICER_1, null);
        await(() -> {
            sync.heartbeat();
            return e.frames().contains("HEARTBEAT 1");
        }, e::frames);
    }

    @Test
    void failedReadIsRetriedAndNothingIsLost() throws Exception {
        FakeEmitter e = open(ADMIN, null);
        await(() -> e.frames().size() == 1, e::frames);
        int before = dispatchReads.get();
        readFailure = new IllegalStateException("database away");
        enter(1);
        await(() -> dispatchReads.get() > before, dispatchReads::get);
        enter(1);
        readFailure = null;
        awaitFrames(e, List.of("HELLO 0", "VEHICLE_ENTERED 1", "VEHICLE_ENTERED 2"));
    }

    @Test
    void withoutClientsACommitReadsNothing() throws Exception {
        for (int i = 0; i < 5; i++) enter(1);
        Thread.sleep(200);
        assertEquals(0, dispatchReads.get());
        FakeEmitter e = open(ADMIN, null);
        enter(1);
        awaitFrames(e, List.of("HELLO 5", "VEHICLE_ENTERED 6"));
    }

    @Test
    void deactivatedUserGetsTheEventAndThenTheStreamEnds() throws Exception {
        FakeEmitter e = open(OFFICER_1, null);
        FakeEmitter other = open(OFFICER_2, null);
        tx.executeWithoutResult(s -> {
            sync.userEvent(SyncEventType.USER_DEACTIVATED, 7L, Map.of("userId", 7));
            sync.closeUserStreams(7L);
        });
        await(() -> e.completed, e::frames);
        assertEquals(List.of("HELLO 0", "USER_DEACTIVATED 1"), e.frames());
        assertFalse(other.completed);
        assertEquals(java.util.Set.of(8L), sync.connectedUserIds());
    }

    @Test
    void changedZoneEndsTheStreamButARenameDoesNot() throws Exception {
        FakeEmitter e = open(OFFICER_1, null);
        Map<String, Object> p = new HashMap<>(Map.of("userId", 7, "username", "a", "zoneId", 1, "role", "OFFICER"));
        sync.userEvent(SyncEventType.USER_UPDATED, 7L, p);
        await(() -> e.frames().contains("USER_UPDATED 1"), e::frames);
        assertEquals(1, sync.connectedCount());
        p.put("zoneId", 2);
        sync.userEvent(SyncEventType.USER_UPDATED, 7L, p);
        await(() -> e.completed, e::frames);
        assertEquals("USER_UPDATED 2", e.frames().get(2));
    }

    @Test
    void shutdownDoesNotWaitForASlowClient() throws Exception {
        FakeEmitter slow = new FakeEmitter();
        slow.gate = new CountDownLatch(1);
        sync.connect(OFFICER_1, null, slow);
        assertTrue(slow.blockedInSend.await(10, TimeUnit.SECONDS));
        FakeEmitter idle = open(ADMIN, null);
        CompletableFuture.runAsync(sync::closeAllStreams).get(5, TimeUnit.SECONDS);
        await(() -> idle.completed, idle::frames);
        assertEquals(0, sync.connectedCount());
        FakeEmitter late = open(ADMIN, null); // a stream opened during shutdown must not hold it up
        await(() -> late.completed, late::frames);
    }
}

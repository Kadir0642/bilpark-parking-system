package com.bilpark.backend.sync;

import com.bilpark.backend.common.Overload;
import com.bilpark.backend.model.SyncEvent;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.web.servlet.mvc.method.annotation.SseEmitter;

import java.util.ArrayList;
import java.util.List;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.ScheduledThreadPoolExecutor;
import java.util.concurrent.ThreadFactory;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * The connected SSE clients and the single dispatcher that feeds them. A committed write only wakes the dispatcher;
 * it reads the committed rows after its position from sync_events, in id order, and queues each one at the clients
 * that may see it. sync_events is the only source, so a transaction with an unknown outcome or a row written by
 * another instance is picked up by the next read as well.
 *
 * There is no polling: without a commit there is no read, and without a client a commit causes none either.
 */
final class SseHub {

    private static final Logger log = LoggerFactory.getLogger(SseHub.class);

    /** What the hub needs from the event log. */
    interface EventSource {
        /** Committed events after the version, oldest first, at most {@link #BATCH}. */
        List<SyncEvent> after(long version);

        SseClient.Frame frame(SyncEvent e);

        /** The viewer after this event: another one when it changes what the client may see, else the same. */
        SyncViewer viewerAfter(SyncEvent e, SyncViewer viewer);
    }

    static final int BATCH = 200;
    /** Senders block only on a client whose socket buffer is full, until the server's write timeout. */
    private static final int SENDER_THREADS = 16;
    private static final long MAX_RETRY_SECONDS = 30;

    private final EventSource source;
    private final List<SseClient> clients = new CopyOnWriteArrayList<>();
    private final ScheduledThreadPoolExecutor dispatcher;
    private final ThreadPoolExecutor senders;

    private final Object positionLock = new Object();
    /** Last dispatched version; -1 while nobody listens. The first client sets it to the version it starts from. */
    private long position = -1;

    private final AtomicBoolean dispatchQueued = new AtomicBoolean();
    private final AtomicBoolean checkOnHeartbeat = new AtomicBoolean();
    private final Set<Long> usersToClose = ConcurrentHashMap.newKeySet();
    private volatile boolean stopping;

    // dispatcher thread only
    private int failures;
    private ScheduledFuture<?> retry;

    SseHub(EventSource source) {
        this.source = source;
        dispatcher = new ScheduledThreadPoolExecutor(1, daemon("sync-dispatch"));
        dispatcher.setRemoveOnCancelPolicy(true);
        senders = new ThreadPoolExecutor(SENDER_THREADS, SENDER_THREADS, 60, TimeUnit.SECONDS,
                new LinkedBlockingQueue<>(), daemon("sse-send"));
        senders.allowCoreThreadTimeOut(true);
    }

    private static ThreadFactory daemon(String name) {
        AtomicInteger n = new AtomicInteger();
        return r -> {
            Thread t = new Thread(r, name + "-" + n.incrementAndGet());
            t.setDaemon(true);
            return t;
        };
    }

    // ---- clients ----------------------------------------------------------------------------

    /** From here on every newly dispatched event piles up at the client until {@link SseClient#start}. */
    SseClient register(SyncViewer viewer, SseEmitter emitter) {
        SseClient client = new SseClient(viewer, emitter, senders, clients::remove);
        synchronized (positionLock) {
            clients.add(client);
        }
        if (stopping) client.abandon();
        return client;
    }

    /**
     * The registered client starts from this version, read from the database after it was registered.
     * Lowering the position (a client that read just before the last dispatch, or a reset database) only repeats
     * events, which the clients ignore.
     */
    void startFrom(long version) {
        synchronized (positionLock) {
            if (position >= 0 && position <= version) return;
            position = version;
        }
        wake(); // a commit since that read may have found no position to dispatch from
    }

    int size() {
        return clients.size();
    }

    List<SseClient> clients() {
        return clients;
    }

    // ---- dispatching ------------------------------------------------------------------------

    /** There may be new committed events. Never blocks. */
    void wake() {
        if (!dispatchQueued.compareAndSet(false, true)) return;
        try {
            dispatcher.execute(this::dispatch);
        } catch (RejectedExecutionException e) {
            // the application is shutting down; clients catch up after they reconnect
        }
    }

    /** The outcome of a commit is unknown: look again a little later, when the database has settled it. */
    void checkLater() {
        checkOnHeartbeat.set(true);
    }

    /** Ends every stream of the user once the events committed so far are queued. Never blocks. */
    void closeUser(Long userId) {
        if (userId == null) return;
        usersToClose.add(userId);
        wake();
    }

    private void dispatch() {
        dispatchQueued.set(false); // first: a wake-up from now on starts another run
        List<Long> closing = new ArrayList<>(usersToClose);
        try {
            dispatchNewEvents();
            failures = 0;
        } catch (Throwable ex) {
            retryLater(ex);
        } finally {
            closing.forEach(usersToClose::remove);
            for (SseClient c : clients) {
                if (closing.contains(c.viewer.userId())) c.finish();
            }
        }
    }

    private void dispatchNewEvents() {
        while (true) {
            long from;
            synchronized (positionLock) {
                if (clients.isEmpty()) position = -1;
                from = position;
            }
            if (from < 0) return;
            List<SyncEvent> events = source.after(from);
            for (SyncEvent e : events) {
                SseClient.Frame frame = null;
                for (SseClient c : clients) {
                    if (!SyncService.isVisible(e, c.viewer)) continue;
                    if (frame == null) frame = source.frame(e);
                    c.offer(frame);
                    c.viewer = source.viewerAfter(e, c.viewer);
                }
            }
            if (!events.isEmpty()) {
                synchronized (positionLock) {
                    position = events.get(events.size() - 1).getId();
                }
            }
            if (events.size() < BATCH) return;
        }
    }

    /** Only runs while a known commit is waiting to be sent, so an idle database is left alone. */
    private void retryLater(Throwable ex) {
        long delay = Math.min(MAX_RETRY_SECONDS, 1L << Math.min(failures, 5));
        failures++;
        if (Overload.shouldLog()) log.warn("Canlı olaylar okunamadı, {} sn sonra yeniden denenecek: {}", delay, ex.toString());
        if (retry != null) retry.cancel(false);
        try {
            retry = dispatcher.schedule(this::wake, delay, TimeUnit.SECONDS);
        } catch (RejectedExecutionException e) {
            // the application is shutting down
        }
    }

    // ---- lifecycle --------------------------------------------------------------------------

    void heartbeat(String at) {
        if (clients.isEmpty()) return;
        if (checkOnHeartbeat.getAndSet(false)) wake();
        for (SseClient c : clients) c.heartbeat(at);
    }

    /** Ends every stream without waiting for slow clients; streams opened from now on end at once. */
    void stop() {
        stopping = true;
        for (SseClient c : clients) c.abandon();
    }

    void shutdown() {
        dispatcher.shutdownNow();
        senders.shutdownNow();
    }
}

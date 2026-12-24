package com.bilpark.backend.sync;

import org.springframework.web.servlet.mvc.method.annotation.SseEmitter;

import java.util.ArrayDeque;
import java.util.List;
import java.util.concurrent.Executor;
import java.util.concurrent.RejectedExecutionException;
import java.util.function.Consumer;

/**
 * One open SSE connection: a bounded queue of frames that one sender task at a time writes to the socket.
 * Queueing never blocks and the monitor is never held during a socket write or a database call, so a slow phone
 * only delays itself. When it falls too far behind, its queue is dropped and the stream ends: the client reconnects
 * with its last version and gets the rest from sync_events.
 */
final class SseClient {

    static final int MAX_QUEUED = 1000;

    /** version is 0 for frames that are not events. */
    record Frame(long version, String name, String data) {
        SseEmitter.SseEventBuilder toSse() {
            SseEmitter.SseEventBuilder b = SseEmitter.event();
            if (version > 0) b.id(String.valueOf(version));
            return b.name(name).data(data);
        }
    }

    volatile SyncViewer viewer; // changed only by the dispatcher, when the user gets another role or zone
    private final SseEmitter emitter;
    private final Executor senders;
    private final Consumer<SseClient> onGone; // no longer a receiver; may be called more than once

    // guarded by this
    private ArrayDeque<Frame> queue = new ArrayDeque<>();
    private boolean started;       // false while connect() still reads the replay: events only pile up
    private boolean sending;       // a sender task is queued or running
    private boolean ending;        // complete the stream once the queue is empty
    private boolean abandoned;     // ending without sending what is left
    private boolean closed;
    private long cursor;           // events up to here are queued, sent or covered by HELLO / RESET
    private long newestVisible;    // what HEARTBEAT reports

    SseClient(SyncViewer viewer, SseEmitter emitter, Executor senders, Consumer<SseClient> onGone) {
        this.viewer = viewer;
        this.emitter = emitter;
        this.senders = senders;
        this.onGone = onGone;
        emitter.onCompletion(this::gone);
        emitter.onTimeout(this::gone);
        emitter.onError(t -> gone());
    }

    /**
     * Sends the opening frames, then the events that arrived meanwhile and are newer than the cursor.
     *
     * @param cursor        everything visible up to this version is covered by the opening frames
     * @param newestVisible newest version this client must have after the opening frames
     */
    synchronized void start(List<Frame> opening, long cursor, long newestVisible) {
        if (closed) return;
        ArrayDeque<Frame> waiting = queue;
        queue = new ArrayDeque<>();
        this.cursor = cursor;
        this.newestVisible = newestVisible;
        started = true;
        if (!abandoned) {
            queue.addAll(opening);
            for (Frame f : waiting) enqueueEvent(f);
        }
        schedule();
    }

    /** Offers an event this client may see. Already covered versions are ignored, so offering twice is harmless. */
    synchronized void offer(Frame event) {
        if (closed || ending) return;
        enqueueEvent(event);
        schedule();
    }

    private void enqueueEvent(Frame f) {
        if (started) {
            if (f.version() <= cursor) return;
            cursor = f.version();
            newestVisible = f.version();
        }
        if (queue.size() >= MAX_QUEUED) {
            abandon();
        } else if (!abandoned) {
            queue.add(f);
        }
    }

    /** Skipped while other frames are on their way: they prove the connection as well. */
    synchronized void heartbeat(String at) {
        if (!started || closed || ending || sending) return;
        queue.add(new Frame(0, "HEARTBEAT", "{\"version\":" + newestVisible + ",\"at\":\"" + at + "\"}"));
        schedule();
    }

    /** Ends the stream after everything queued so far has been sent. */
    synchronized void finish() {
        if (closed) return;
        ending = true;
        onGone.accept(this);
        schedule();
    }

    /** Ends the stream without sending what is queued. */
    synchronized void abandon() {
        if (closed) return;
        abandoned = true;
        queue.clear();
        finish();
    }

    /** The connection is gone, or was never handed to the web layer. */
    synchronized void gone() {
        closed = true;
        queue.clear();
        onGone.accept(this);
    }

    private void schedule() {
        if (!started || sending || closed || (queue.isEmpty() && !ending)) return;
        sending = true;
        try {
            senders.execute(this::sendQueued);
        } catch (RejectedExecutionException e) {
            sending = false; // the application is shutting down
        }
    }

    private void sendQueued() {
        while (true) {
            Frame next;
            synchronized (this) {
                next = closed ? null : queue.poll();
                if (next == null) {
                    sending = false;
                    if (closed || !ending) return;
                    closed = true;
                }
            }
            try {
                if (next == null) {
                    emitter.complete();
                    return;
                }
                emitter.send(next.toSse());
            } catch (Throwable ex) {
                gone();
                failQuietly(ex);
                return;
            }
        }
    }

    private void failQuietly(Throwable ex) {
        try {
            emitter.completeWithError(ex);
        } catch (Exception ignored) {
            // already gone
        }
    }

    synchronized int queued() {
        return queue.size();
    }
}

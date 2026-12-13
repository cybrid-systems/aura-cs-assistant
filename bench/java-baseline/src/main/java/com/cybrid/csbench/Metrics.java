package com.cybrid.csbench;

import org.springframework.stereotype.Component;

import java.util.concurrent.atomic.AtomicLong;

@Component
public class Metrics {
    public final AtomicLong wsSnapshotOk = new AtomicLong();
    public final AtomicLong wsSnapshotFail = new AtomicLong();
    public final AtomicLong pushFrames = new AtomicLong();
    public final AtomicLong wsActive = new AtomicLong();
    public final AtomicLong httpRequests = new AtomicLong();
    public final AtomicLong http2xx = new AtomicLong();
    public final AtomicLong http4xx = new AtomicLong();
    public final AtomicLong http5xx = new AtomicLong();

    public void status(int code) {
        httpRequests.incrementAndGet();
        if (code >= 200 && code < 300) http2xx.incrementAndGet();
        else if (code >= 400 && code < 500) http4xx.incrementAndGet();
        else if (code >= 500) http5xx.incrementAndGet();
    }

    public String prometheus() {
        return "ws_snapshot_ok_total " + wsSnapshotOk.get() + "\n" +
                "ws_snapshot_fail_total " + wsSnapshotFail.get() + "\n" +
                "push_frames_total " + pushFrames.get() + "\n" +
                "ws_active " + wsActive.get() + "\n" +
                "http_requests_total " + httpRequests.get() + "\n" +
                "http_status_2xx_total " + http2xx.get() + "\n" +
                "http_status_4xx_total " + http4xx.get() + "\n" +
                "http_status_5xx_total " + http5xx.get() + "\n";
    }
}

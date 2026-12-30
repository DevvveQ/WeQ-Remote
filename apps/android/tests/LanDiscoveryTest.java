package io.github.weqdevs.remote;

import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

public final class LanDiscoveryTest {
    public static void main(String[] args) throws Exception {
        String fp = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
        String id = LanDiscovery.discoveryId(fp);
        if (id == null || id.length() != 16 || !id.matches("[a-f0-9]{16}")) {
            throw new AssertionError("invalid discoveryId: " + id);
        }
        if (!id.equals(LanDiscovery.discoveryId(fp.toUpperCase(java.util.Locale.ROOT)))) {
            throw new AssertionError("discoveryId must be case-insensitive");
        }
        if (LanDiscovery.discoveryId("short") != null || LanDiscovery.discoveryId(null) != null) {
            throw new AssertionError("invalid fingerprint must return null");
        }

        Map<String, byte[]> attrs = new HashMap<>();
        attrs.put("v", "1".getBytes(StandardCharsets.UTF_8));
        attrs.put("id", id.getBytes(StandardCharsets.UTF_8));
        if (!LanDiscovery.matchesRecord(id, attrs)) {
            throw new AssertionError("expected matching TXT record");
        }
        attrs.put("v", "2".getBytes(StandardCharsets.UTF_8));
        if (LanDiscovery.matchesRecord(id, attrs)) {
            throw new AssertionError("unsupported TXT version must fail");
        }
        attrs.put("v", "1".getBytes(StandardCharsets.UTF_8));
        attrs.put("id", "0000000000000000".getBytes(StandardCharsets.UTF_8));
        if (LanDiscovery.matchesRecord(id, attrs)) {
            throw new AssertionError("mismatched TXT id must fail");
        }

        if (!"https://192.168.1.25:7691".equals(LanDiscovery.normalizeDiscoveredEndpoint("192.168.1.25", 7691))) {
            throw new AssertionError("valid RFC1918 192.168 failed");
        }
        if (!"https://10.0.0.8:8443".equals(LanDiscovery.normalizeDiscoveredEndpoint("10.0.0.8", 8443))) {
            throw new AssertionError("valid RFC1918 10/8 failed");
        }
        if (!"https://172.16.4.2:7691".equals(LanDiscovery.normalizeDiscoveredEndpoint("172.16.4.2", 7691))) {
            throw new AssertionError("valid RFC1918 172.16/12 failed");
        }
        for (String bad : new String[]{"100.64.0.10", "127.0.0.1", "8.8.8.8", "172.32.0.1", "::1", "host.local"}) {
            if (LanDiscovery.normalizeDiscoveredEndpoint(bad, 7691) != null) {
                throw new AssertionError("must reject non-LAN host: " + bad);
            }
        }
        if (LanDiscovery.normalizeDiscoveredEndpoint("192.168.1.25", 0) != null
            || LanDiscovery.normalizeDiscoveredEndpoint("192.168.1.25", 70000) != null) {
            throw new AssertionError("must reject invalid port");
        }

        List<String> filtered = LanDiscovery.filterNewCandidates(
            Arrays.asList("https://192.168.1.8:7691", "https://192.168.1.9:7691", "https://192.168.1.9:7691"),
            Collections.singletonList("https://192.168.1.8:7691")
        );
        if (filtered.size() != 1 || !"https://192.168.1.9:7691".equals(filtered.get(0))) {
            throw new AssertionError("unexpected filtered candidates: " + filtered);
        }

        if (!"weq-abc".equals(LanDiscovery.serviceKey("  WeQ-ABC  "))) {
            throw new AssertionError("serviceKey must normalize trim + lowercase");
        }
        if (LanDiscovery.serviceKey(null) != null || LanDiscovery.serviceKey("   ") != null) {
            throw new AssertionError("blank serviceKey must return null");
        }
        String prefix = "weq-" + id.substring(0, 8);
        if (!LanDiscovery.isPreferredServiceName(prefix, id)
            || !LanDiscovery.isPreferredServiceName(prefix.toUpperCase(java.util.Locale.ROOT) + " (2)", id)) {
            throw new AssertionError("target service name prefix must be prioritized case-insensitively");
        }
        if (LanDiscovery.isPreferredServiceName("weq-00000000", id)
            || LanDiscovery.isPreferredServiceName(null, id)) {
            throw new AssertionError("non-target service name must not be prioritized");
        }

        LanDiscovery.CancelToken token = new LanDiscovery.CancelToken();
        final Object waiterLock = new Object();
        final java.util.concurrent.CountDownLatch waiting = new java.util.concurrent.CountDownLatch(1);
        final java.util.concurrent.CountDownLatch woke = new java.util.concurrent.CountDownLatch(1);
        if (!token.attach(waiterLock)) {
            throw new AssertionError("fresh CancelToken must accept attach");
        }
        Thread waiter = new Thread(() -> {
            synchronized (waiterLock) {
                waiting.countDown();
                while (!token.isCancelled()) {
                    try { waiterLock.wait(5000L); } catch (InterruptedException ignored) { break; }
                }
            }
            woke.countDown();
        });
        waiter.start();
        if (!waiting.await(1, java.util.concurrent.TimeUnit.SECONDS)) {
            throw new AssertionError("waiter did not start");
        }
        long cancelStart = System.nanoTime();
        token.cancel();
        if (!woke.await(1, java.util.concurrent.TimeUnit.SECONDS)) {
            throw new AssertionError("CancelToken.cancel() did not wake waiter");
        }
        long cancelElapsedMs = java.util.concurrent.TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - cancelStart);
        if (cancelElapsedMs >= 1000L) {
            throw new AssertionError("CancelToken wakeup too slow: " + cancelElapsedMs + "ms");
        }
        if (token.attach(new Object())) {
            throw new AssertionError("cancelled token must reject subsequent attach");
        }
        token.detach(waiterLock);

        LanDiscovery.DiscoveryResult noWifi = LanDiscovery.DiscoveryResult.empty(LanDiscovery.DiscoveryStatus.NO_WIFI);
        if (noWifi.status != LanDiscovery.DiscoveryStatus.NO_WIFI || !noWifi.endpoints.isEmpty()) {
            throw new AssertionError("unexpected NO_WIFI discovery result");
        }
        java.util.ArrayList<String> mutableEndpoints = new java.util.ArrayList<>(Collections.singletonList("https://192.168.1.9:7691"));
        LanDiscovery.DiscoveryResult okResult = new LanDiscovery.DiscoveryResult(mutableEndpoints, LanDiscovery.DiscoveryStatus.OK);
        mutableEndpoints.clear();
        if (okResult.status != LanDiscovery.DiscoveryStatus.OK || okResult.endpoints.size() != 1) {
            throw new AssertionError("DiscoveryResult must copy endpoints defensively");
        }
        System.out.println("LanDiscoveryTest passed");
    }
}

package io.github.weqdevs.remote;

import android.content.Context;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.net.wifi.WifiManager;
import android.os.Build;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Queue;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.Executor;
import java.util.concurrent.TimeUnit;

/**
 * Android 原生 NsdManager 局域网 mDNS 按需发现封装。
 * 仅在短暂探测窗口内持有多播锁并注册监听，结束时彻底释放，不常驻后台。
 */
final class AndroidLanDiscovery {
    private static final long MATCH_SETTLE_MS = 350L;

    private AndroidLanDiscovery() { }

    static List<String> discover(Context context, String fingerprint, long timeoutMillis) {
        ArrayList<String> empty = new ArrayList<>();
        String expectedId = LanDiscovery.discoveryId(fingerprint);
        if (context == null || expectedId == null) return empty;
        NsdManager nsd = (NsdManager) context.getApplicationContext().getSystemService(Context.NSD_SERVICE);
        if (nsd == null) return empty;
        long budgetMs = timeoutMillis > 0 ? Math.min(timeoutMillis, 8000L) : LanDiscovery.DEFAULT_TIMEOUT_MS;

        WifiManager.MulticastLock multicastLock = null;
        try {
            WifiManager wifi = (WifiManager) context.getApplicationContext().getSystemService(Context.WIFI_SERVICE);
            if (wifi != null) {
                multicastLock = wifi.createMulticastLock("weq-remote-mdns");
                multicastLock.setReferenceCounted(false);
                multicastLock.acquire();
            }
        } catch (Throwable ignored) {
            multicastLock = null;
        }

        final Object lock = new Object();
        final LinkedHashSet<String> found = new LinkedHashSet<>();
        final CountDownLatch firstMatch = new CountDownLatch(1);
        final CountDownLatch discoveryFailed = new CountDownLatch(1);
        final boolean[] stopped = { false };
        final ArrayList<Object> registeredCallbacks = new ArrayList<>();
        final Queue<NsdServiceInfo> legacyQueue = new ArrayDeque<>();
        final boolean[] legacyResolving = { false };
        // acceptResolved 短小无阻塞，直接同步执行，避免销毁线程池后与 NsdManager 异步反注册回调竞态抛出 RejectedExecutionException。
        final Executor directExecutor = Runnable::run;

        final Runnable[] pumpLegacy = new Runnable[1];
        pumpLegacy[0] = () -> {
            NsdServiceInfo next;
            synchronized (lock) {
                if (stopped[0] || legacyResolving[0]) return;
                next = legacyQueue.poll();
                if (next == null) return;
                legacyResolving[0] = true;
            }
            try {
                nsd.resolveService(next, new NsdManager.ResolveListener() {
                    @Override public void onResolveFailed(NsdServiceInfo serviceInfo, int errorCode) {
                        synchronized (lock) { legacyResolving[0] = false; }
                        pumpLegacy[0].run();
                    }
                    @Override public void onServiceResolved(NsdServiceInfo resolved) {
                        acceptResolved(resolved, expectedId, lock, stopped, found, firstMatch);
                        synchronized (lock) { legacyResolving[0] = false; }
                        pumpLegacy[0].run();
                    }
                });
            } catch (Throwable ignored) {
                synchronized (lock) { legacyResolving[0] = false; }
                pumpLegacy[0].run();
            }
        };

        NsdManager.DiscoveryListener discoveryListener = new NsdManager.DiscoveryListener() {
            @Override public void onStartDiscoveryFailed(String serviceType, int errorCode) {
                discoveryFailed.countDown();
            }
            @Override public void onStopDiscoveryFailed(String serviceType, int errorCode) { }
            @Override public void onDiscoveryStarted(String regType) { }
            @Override public void onDiscoveryStopped(String serviceType) { }
            @Override public void onServiceLost(NsdServiceInfo service) { }
            @Override public void onServiceFound(NsdServiceInfo service) {
                if (Build.VERSION.SDK_INT >= 34) {
                    NsdManager.ServiceInfoCallback cb = new NsdManager.ServiceInfoCallback() {
                        @Override public void onServiceInfoCallbackRegistrationFailed(int errorCode) { }
                        @Override public void onServiceLost() { }
                        @Override public void onServiceInfoCallbackUnregistered() { }
                        @Override public void onServiceUpdated(NsdServiceInfo info) {
                            acceptResolved(info, expectedId, lock, stopped, found, firstMatch);
                        }
                    };
                    synchronized (lock) {
                        if (stopped[0]) return;
                        registeredCallbacks.add(cb);
                    }
                    try {
                        nsd.registerServiceInfoCallback(service, directExecutor, cb);
                    } catch (Throwable ignored) {
                        synchronized (lock) { registeredCallbacks.remove(cb); }
                        return;
                    }
                    boolean unregisterNow;
                    synchronized (lock) {
                        unregisterNow = stopped[0] && registeredCallbacks.remove(cb);
                    }
                    if (unregisterNow) {
                        try { nsd.unregisterServiceInfoCallback(cb); } catch (Throwable ignored) { }
                    }
                } else {
                    synchronized (lock) {
                        if (stopped[0]) return;
                        legacyQueue.add(service);
                    }
                    pumpLegacy[0].run();
                }
            }
        };

        boolean started = false;
        try {
            nsd.discoverServices(LanDiscovery.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, discoveryListener);
            started = true;
            long deadlineNanos = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(budgetMs);
            while (System.nanoTime() < deadlineNanos) {
                if (discoveryFailed.getCount() == 0) break;
                long remainingMs = TimeUnit.NANOSECONDS.toMillis(deadlineNanos - System.nanoTime());
                if (remainingMs <= 0) break;
                if (firstMatch.await(Math.min(remainingMs, 100L), TimeUnit.MILLISECONDS)) {
                    // 首个命中后再给短宽限期，收齐同台电脑多网卡 IPv4 记录。
                    long settleMs = Math.min(MATCH_SETTLE_MS, Math.max(0L, TimeUnit.NANOSECONDS.toMillis(deadlineNanos - System.nanoTime())));
                    if (settleMs > 0) Thread.sleep(settleMs);
                    break;
                }
            }
        } catch (InterruptedException interrupted) {
            Thread.currentThread().interrupt();
        } catch (Throwable ignored) {
        } finally {
            ArrayList<Object> callbacksToUnregister;
            synchronized (lock) {
                stopped[0] = true;
                legacyQueue.clear();
                callbacksToUnregister = new ArrayList<>(registeredCallbacks);
                registeredCallbacks.clear();
            }
            if (Build.VERSION.SDK_INT >= 34) {
                for (Object obj : callbacksToUnregister) {
                    try {
                        nsd.unregisterServiceInfoCallback((NsdManager.ServiceInfoCallback) obj);
                    } catch (Throwable ignored) { }
                }
            }
            if (started) {
                try { nsd.stopServiceDiscovery(discoveryListener); } catch (Throwable ignored) { }
            }
            if (multicastLock != null) {
                try {
                    if (multicastLock.isHeld()) multicastLock.release();
                } catch (Throwable ignored) { }
            }
        }

        synchronized (lock) {
            return new ArrayList<>(found);
        }
    }

    private static void acceptResolved(
        NsdServiceInfo info,
        String expectedId,
        Object lock,
        boolean[] stopped,
        LinkedHashSet<String> found,
        CountDownLatch firstMatch
    ) {
        if (info == null || !LanDiscovery.matchesRecord(expectedId, info.getAttributes())) return;
        int port = info.getPort();
        ArrayList<String> matched = new ArrayList<>();
        if (Build.VERSION.SDK_INT >= 34) {
            List<InetAddress> addresses = info.getHostAddresses();
            if (addresses != null) {
                for (InetAddress address : addresses) {
                    if (address instanceof Inet4Address) {
                        String endpoint = LanDiscovery.normalizeDiscoveredEndpoint(address.getHostAddress(), port);
                        if (endpoint != null) matched.add(endpoint);
                    }
                }
            }
        }
        if (matched.isEmpty()) {
            InetAddress host = info.getHost();
            if (host instanceof Inet4Address) {
                String endpoint = LanDiscovery.normalizeDiscoveredEndpoint(host.getHostAddress(), port);
                if (endpoint != null) matched.add(endpoint);
            }
        }
        if (matched.isEmpty()) return;
        synchronized (lock) {
            if (stopped[0]) return;
            found.addAll(matched);
        }
        firstMatch.countDown();
    }
}

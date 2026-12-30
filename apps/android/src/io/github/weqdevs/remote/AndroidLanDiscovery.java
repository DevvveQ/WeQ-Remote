package io.github.weqdevs.remote;

import android.content.Context;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.net.wifi.WifiManager;
import android.os.Build;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Deque;
import java.util.HashSet;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Set;
import java.util.concurrent.Executor;
import java.util.concurrent.TimeUnit;

/**
 * Android 原生 NsdManager 局域网 mDNS 按需发现封装。
 * 仅在短暂探测窗口内持有多播锁并注册监听，结束或取消时立刻释放，不常驻后台。
 */
final class AndroidLanDiscovery {
    private static final long MATCH_SETTLE_MS = 350L;

    private AndroidLanDiscovery() { }

    static LanDiscovery.DiscoveryResult discover(Context context, String fingerprint, long timeoutMillis) {
        return discover(context, fingerprint, timeoutMillis, null);
    }

    static LanDiscovery.DiscoveryResult discover(
        Context context,
        String fingerprint,
        long timeoutMillis,
        LanDiscovery.CancelToken cancelToken
    ) {
        if (isCancelled(cancelToken)) return LanDiscovery.DiscoveryResult.empty(LanDiscovery.DiscoveryStatus.CANCELLED);
        String expectedId = LanDiscovery.discoveryId(fingerprint);
        if (context == null || expectedId == null) {
            return LanDiscovery.DiscoveryResult.empty(LanDiscovery.DiscoveryStatus.FAILED);
        }
        if (!hasLanTransport(context)) {
            return LanDiscovery.DiscoveryResult.empty(LanDiscovery.DiscoveryStatus.NO_WIFI);
        }
        NsdManager nsd = (NsdManager) context.getApplicationContext().getSystemService(Context.NSD_SERVICE);
        if (nsd == null) return LanDiscovery.DiscoveryResult.empty(LanDiscovery.DiscoveryStatus.FAILED);
        long budgetMs = timeoutMillis > 0 ? Math.min(timeoutMillis, 8000L) : LanDiscovery.DEFAULT_TIMEOUT_MS;

        final Object lock = new Object();
        if (cancelToken != null && !cancelToken.attach(lock)) {
            return LanDiscovery.DiscoveryResult.empty(LanDiscovery.DiscoveryStatus.CANCELLED);
        }

        WifiManager.MulticastLock multicastLock = null;
        final LinkedHashSet<String> found = new LinkedHashSet<>();
        final boolean[] hasMatch = { false };
        final boolean[] discoveryFailed = { false };
        final boolean[] stopped = { false };
        final Set<String> seenServices = new HashSet<>();
        final ArrayList<Object> registeredCallbacks = new ArrayList<>();
        final Deque<NsdServiceInfo> legacyQueue = new ArrayDeque<>();
        final boolean[] legacyResolving = { false };
        // acceptResolved 短小无阻塞，直接同步执行，避免销毁线程池后与 NsdManager 异步反注册回调竞态抛出 RejectedExecutionException。
        final Executor directExecutor = Runnable::run;

        final Runnable[] pumpLegacy = new Runnable[1];
        pumpLegacy[0] = () -> {
            NsdServiceInfo next;
            synchronized (lock) {
                if (stopped[0] || legacyResolving[0] || isCancelled(cancelToken)) return;
                next = legacyQueue.pollFirst();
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
                        acceptResolved(resolved, expectedId, lock, stopped, found, hasMatch);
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
                synchronized (lock) {
                    discoveryFailed[0] = true;
                    lock.notifyAll();
                }
            }
            @Override public void onStopDiscoveryFailed(String serviceType, int errorCode) { }
            @Override public void onDiscoveryStarted(String regType) { }
            @Override public void onDiscoveryStopped(String serviceType) { }
            @Override public void onServiceLost(NsdServiceInfo service) { }
            @Override public void onServiceFound(NsdServiceInfo service) {
                if (service == null || isCancelled(cancelToken)) return;
                String serviceKey = LanDiscovery.serviceKey(service.getServiceName());
                if (serviceKey == null) return;
                if (Build.VERSION.SDK_INT >= 34) {
                    NsdManager.ServiceInfoCallback cb;
                    synchronized (lock) {
                        if (stopped[0] || isCancelled(cancelToken) || !seenServices.add(serviceKey)) return;
                        cb = new NsdManager.ServiceInfoCallback() {
                            @Override public void onServiceInfoCallbackRegistrationFailed(int errorCode) { }
                            @Override public void onServiceLost() { }
                            @Override public void onServiceInfoCallbackUnregistered() { }
                            @Override public void onServiceUpdated(NsdServiceInfo info) {
                                acceptResolved(info, expectedId, lock, stopped, found, hasMatch);
                            }
                        };
                        registeredCallbacks.add(cb);
                    }
                    try {
                        nsd.registerServiceInfoCallback(service, directExecutor, cb);
                    } catch (Throwable ignored) {
                        synchronized (lock) {
                            registeredCallbacks.remove(cb);
                            seenServices.remove(serviceKey);
                        }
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
                    boolean preferred = LanDiscovery.isPreferredServiceName(service.getServiceName(), expectedId);
                    synchronized (lock) {
                        if (stopped[0] || isCancelled(cancelToken) || !seenServices.add(serviceKey)) return;
                        if (preferred) legacyQueue.addFirst(service);
                        else legacyQueue.addLast(service);
                    }
                    pumpLegacy[0].run();
                }
            }
        };

        boolean started = false;
        boolean interruptedFlag = false;
        try {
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
            if (isCancelled(cancelToken)) {
                return LanDiscovery.DiscoveryResult.empty(LanDiscovery.DiscoveryStatus.CANCELLED);
            }
            nsd.discoverServices(LanDiscovery.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, discoveryListener);
            started = true;
            long deadlineNanos = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(budgetMs);
            long settleDeadlineNanos = 0L;
            synchronized (lock) {
                while (true) {
                    if (isCancelled(cancelToken) || discoveryFailed[0]) break;
                    long now = System.nanoTime();
                    if (now >= deadlineNanos) break;
                    long targetDeadlineNanos = deadlineNanos;
                    if (hasMatch[0]) {
                        // 首个命中后再给短宽限期，收齐同台电脑多网卡 IPv4 记录；取消可立刻打断。
                        if (settleDeadlineNanos == 0L) {
                            settleDeadlineNanos = Math.min(deadlineNanos, now + TimeUnit.MILLISECONDS.toNanos(MATCH_SETTLE_MS));
                        }
                        if (now >= settleDeadlineNanos) break;
                        targetDeadlineNanos = settleDeadlineNanos;
                    }
                    long remainingNanos = targetDeadlineNanos - now;
                    long waitMs = remainingNanos / 1_000_000L;
                    int waitNanos = (int) (remainingNanos % 1_000_000L);
                    if (waitMs == 0L && waitNanos == 0) break;
                    lock.wait(waitMs, waitNanos);
                }
            }
        } catch (InterruptedException interrupted) {
            interruptedFlag = true;
            Thread.currentThread().interrupt();
        } catch (Throwable ignored) {
            synchronized (lock) {
                discoveryFailed[0] = true;
            }
        } finally {
            if (cancelToken != null) cancelToken.detach(lock);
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
            if (interruptedFlag || isCancelled(cancelToken)) {
                return LanDiscovery.DiscoveryResult.empty(LanDiscovery.DiscoveryStatus.CANCELLED);
            }
            if (discoveryFailed[0] && found.isEmpty()) {
                return LanDiscovery.DiscoveryResult.empty(LanDiscovery.DiscoveryStatus.FAILED);
            }
            return new LanDiscovery.DiscoveryResult(new ArrayList<>(found), LanDiscovery.DiscoveryStatus.OK);
        }
    }

    @SuppressWarnings("deprecation")
    private static boolean hasLanTransport(Context context) {
        try {
            ConnectivityManager cm = (ConnectivityManager) context.getApplicationContext().getSystemService(Context.CONNECTIVITY_SERVICE);
            if (cm == null) return true;
            Network active = cm.getActiveNetwork();
            if (active != null) {
                NetworkCapabilities caps = cm.getNetworkCapabilities(active);
                if (caps != null && (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)
                    || caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET))) {
                    return true;
                }
            }
            Network[] all = cm.getAllNetworks();
            if (all != null) {
                for (Network network : all) {
                    NetworkCapabilities caps = cm.getNetworkCapabilities(network);
                    if (caps != null && (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)
                        || caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET))) {
                        return true;
                    }
                }
            }
            return false;
        } catch (Throwable ignored) {
            return true;
        }
    }

    private static boolean isCancelled(LanDiscovery.CancelToken cancelToken) {
        return cancelToken != null && cancelToken.isCancelled();
    }

    private static void acceptResolved(
        NsdServiceInfo info,
        String expectedId,
        Object lock,
        boolean[] stopped,
        LinkedHashSet<String> found,
        boolean[] hasMatch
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
            if (!hasMatch[0]) {
                hasMatch[0] = true;
                lock.notifyAll();
            }
        }
    }
}

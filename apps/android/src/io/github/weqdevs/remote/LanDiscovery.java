package io.github.weqdevs.remote;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.Collection;
import java.util.Collections;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;

/**
 * 局域网 mDNS / DNS-SD 服务发现的纯协议匹配与地址过滤规则。
 * 与电脑端 WeQ 及 iOS 客户端共用同一套服务类型、TXT 标识派生与私网地址白名单。
 */
final class LanDiscovery {
    static final String SERVICE_TYPE = "_weq-remote._tcp.";
    static final String PROTOCOL_VERSION = "1";
    static final long DEFAULT_TIMEOUT_MS = 3000L;

    enum DiscoveryStatus {
        OK, NO_WIFI, FAILED, CANCELLED
    }

    static final class DiscoveryResult {
        final List<String> endpoints;
        final DiscoveryStatus status;

        DiscoveryResult(List<String> endpoints, DiscoveryStatus status) {
            this.endpoints = endpoints == null
                ? Collections.emptyList()
                : Collections.unmodifiableList(new ArrayList<>(endpoints));
            this.status = status == null ? DiscoveryStatus.FAILED : status;
        }

        static DiscoveryResult empty(DiscoveryStatus status) {
            return new DiscoveryResult(Collections.emptyList(), status);
        }
    }

    /**
     * 轻量取消令牌：支持绑定等待锁，在取消时立刻唤醒处于 wait 中的发现扫描。
     */
    static final class CancelToken {
        private final Object guard = new Object();
        private final ArrayList<Object> waiterLocks = new ArrayList<>();
        private volatile boolean cancelled;

        boolean isCancelled() {
            return cancelled;
        }

        boolean attach(Object lock) {
            if (lock == null) return !cancelled;
            synchronized (guard) {
                if (cancelled) return false;
                if (!waiterLocks.contains(lock)) waiterLocks.add(lock);
                return true;
            }
        }

        void detach(Object lock) {
            if (lock == null) return;
            synchronized (guard) {
                waiterLocks.remove(lock);
            }
        }

        void cancel() {
            ArrayList<Object> locks;
            synchronized (guard) {
                if (cancelled) return;
                cancelled = true;
                locks = new ArrayList<>(waiterLocks);
                waiterLocks.clear();
            }
            for (Object lock : locks) {
                synchronized (lock) {
                    lock.notifyAll();
                }
            }
        }
    }

    private LanDiscovery() { }

    static String serviceKey(String serviceName) {
        if (serviceName == null) return null;
        String normalized = serviceName.trim().toLowerCase(Locale.ROOT);
        return normalized.isEmpty() ? null : normalized;
    }

    static boolean isPreferredServiceName(String serviceName, String expectedId) {
        if (serviceName == null || expectedId == null || expectedId.length() < 8) return false;
        String prefix = ("weq-" + expectedId.substring(0, 8)).toLowerCase(Locale.ROOT);
        return serviceName.trim().toLowerCase(Locale.ROOT).startsWith(prefix);
    }

    static String discoveryId(String fingerprint) {
        if (fingerprint == null) return null;
        String normalized = fingerprint.trim().toLowerCase(Locale.ROOT);
        if (!normalized.matches("[a-f0-9]{64}")) return null;
        try {
            byte[] digest = MessageDigest.getInstance("SHA-256")
                .digest(("weq-remote-mdns:" + normalized).getBytes(StandardCharsets.UTF_8));
            StringBuilder out = new StringBuilder(16);
            for (int i = 0; i < 8; i++) {
                out.append(String.format(Locale.ROOT, "%02x", digest[i] & 0xff));
            }
            return out.toString();
        } catch (Exception e) {
            return null;
        }
    }

    static boolean matchesRecord(String expectedId, Map<String, byte[]> attributes) {
        if (expectedId == null || expectedId.isEmpty() || attributes == null) return false;
        String version = attributeString(attributes, "v");
        String id = attributeString(attributes, "id");
        return PROTOCOL_VERSION.equals(version) && id != null && expectedId.equalsIgnoreCase(id);
    }

    private static String attributeString(Map<String, byte[]> attributes, String key) {
        byte[] raw = attributes.get(key);
        if (raw == null) {
            for (Map.Entry<String, byte[]> entry : attributes.entrySet()) {
                if (key.equalsIgnoreCase(entry.getKey())) {
                    raw = entry.getValue();
                    break;
                }
            }
        }
        if (raw == null) return null;
        return new String(raw, StandardCharsets.UTF_8).trim();
    }

    /**
     * 仅接受局域网私有 IPv4（RFC 1918）与有效端口，排除环回、CGNAT、公网与 IPv6。
     */
    static String normalizeDiscoveredEndpoint(String host, int port) {
        if (host == null || port < 1 || port > 65535) return null;
        String trimmed = host.trim();
        String[] parts = trimmed.split("\\.", -1);
        if (parts.length != 4) return null;
        int[] octets = new int[4];
        for (int i = 0; i < 4; i++) {
            try {
                octets[i] = Integer.parseInt(parts[i]);
            } catch (NumberFormatException ignored) {
                return null;
            }
            if (!Integer.toString(octets[i]).equals(parts[i]) || octets[i] < 0 || octets[i] > 255) {
                return null;
            }
        }
        boolean isPrivate = octets[0] == 10
            || (octets[0] == 172 && octets[1] >= 16 && octets[1] <= 31)
            || (octets[0] == 192 && octets[1] == 168);
        if (!isPrivate) return null;
        return "https://" + trimmed + ":" + port;
    }

    static List<String> filterNewCandidates(Collection<String> discovered, Collection<String> existing) {
        LinkedHashSet<String> seen = new LinkedHashSet<>();
        if (existing != null) seen.addAll(existing);
        ArrayList<String> out = new ArrayList<>();
        if (discovered == null) return out;
        for (String ep : discovered) {
            if (ep != null && !ep.isEmpty() && seen.add(ep)) {
                out.add(ep);
            }
        }
        return out;
    }
}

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
        System.out.println("LanDiscoveryTest passed");
    }
}

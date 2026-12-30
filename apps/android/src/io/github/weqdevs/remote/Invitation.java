package io.github.weqdevs.remote;

import java.net.URI;
import java.net.URLDecoder;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.HashMap;
import java.util.Map;
import java.util.ArrayList;
import java.util.List;
import java.util.HashSet;

final class Invitation {
    final String endpoint;
    final List<String> endpoints;
    final String secret;
    final String authKey;
    final long expiresAt;
    final String fingerprint;
    final boolean multiRoute;
    private Invitation(List<String> endpoints, String secret, String authKey, long expiresAt, String fingerprint, boolean multiRoute) { this.endpoints = java.util.Collections.unmodifiableList(new ArrayList<>(endpoints)); this.endpoint = endpoints.get(0); this.secret = secret; this.authKey = authKey; this.expiresAt = expiresAt; this.fingerprint = fingerprint; this.multiRoute = multiRoute; }

    static Invitation parse(String text) throws Exception {
        if (text == null || text.length() > 2048) throw new IllegalArgumentException("配对链接无效");
        URI uri = new URI(text.trim());
        if (!"weq-remote".equals(uri.getScheme()) || !"pair".equals(uri.getHost()) || uri.getUserInfo() != null || uri.getPort() != -1 || !"".equals(uri.getPath()) || uri.getFragment() != null || uri.getRawQuery() == null) throw new IllegalArgumentException("配对链接无效");
        Map<String, String> fields = new HashMap<>();
        List<String> endpoints = new ArrayList<>();
        for (String field : uri.getRawQuery().split("&", -1)) {
            String[] pair = field.split("=", 2);
            if (pair.length != 2) throw new IllegalArgumentException("配对字段无效");
            String key = URLDecoder.decode(pair[0], "UTF-8");
            String value = URLDecoder.decode(pair[1], "UTF-8");
            if ("endpoint".equals(key)) { endpoints.add(value); fields.putIfAbsent(key, value); }
            else if (fields.put(key, value) != null) throw new IllegalArgumentException("配对字段重复");
        }
        boolean multi = "4".equals(fields.get("v"));
        boolean bootstrap = "2".equals(fields.get("v")) || (multi && fields.containsKey("authKey"));
        boolean direct = "3".equals(fields.get("v")) || multi;
        if ((!bootstrap && !direct && !"1".equals(fields.get("v"))) || fields.size() != (multi ? bootstrap ? 6 : 4 : bootstrap ? 5 : direct ? 4 : 3) || !fields.containsKey("endpoint") || !fields.containsKey("invitation") || endpoints.isEmpty() || endpoints.size() > (multi ? 8 : 1) || new HashSet<>(endpoints).size() != endpoints.size()) throw new IllegalArgumentException("配对版本不兼容");
        String fingerprint = direct ? fields.get("fingerprint") : null;
        if (direct && (fingerprint == null || !fingerprint.matches("[a-f0-9]{64}"))) throw new IllegalArgumentException("电脑指纹无效");
        String authKey = null; long expiresAt = 0;
        if (bootstrap) {
            authKey = fields.get("authKey");
            String expiry = fields.get("expiresAt");
            if (authKey == null || !authKey.matches("tskey-auth-[A-Za-z0-9_-]{20,200}") || expiry == null || !expiry.matches("[0-9]{13}")) throw new IllegalArgumentException("入网邀请无效");
            expiresAt = Long.parseLong(expiry);
            long now = System.currentTimeMillis();
            if (expiresAt <= now - 600000L || expiresAt > now + 900000L) throw new IllegalArgumentException("入网邀请已过期或手机时间不正确，请重新生成");
        }
        for (String address : endpoints) validateEndpoint(address, multi ? address.startsWith("https:") : direct);
        if (multi && bootstrap && endpoints.stream().noneMatch(address -> address.startsWith("http:"))) throw new IllegalArgumentException("缺少内嵌网络地址");
        String secret = fields.get("invitation");
        if (!secret.matches("[a-f0-9]{64}")) throw new IllegalArgumentException("邀请无效");
        return new Invitation(endpoints, secret, authKey, expiresAt, fingerprint, multi);
    }

    static void validateEndpoint(String address, boolean direct) throws Exception {
        URI endpoint = new URI(address);
        String host = endpoint.getHost();
        if (!(direct ? "https" : "http").equals(endpoint.getScheme()) || endpoint.getUserInfo() != null || endpoint.getPort() < 1 || endpoint.getPort() > 65535 || !"".equals(endpoint.getPath()) || endpoint.getRawQuery() != null || endpoint.getFragment() != null || host == null) throw new IllegalArgumentException("电脑地址无效");
        String[] parts = host.split("\\.", -1);
        if (parts.length != 4) throw new IllegalArgumentException(direct ? "只允许局域网或 Tailscale 网络地址" : "只允许 Tailscale 网络地址");
        int[] octets = new int[4];
        for (int i = 0; i < 4; i++) {
            octets[i] = Integer.parseInt(parts[i]);
            if (!Integer.toString(octets[i]).equals(parts[i]) || octets[i] < 0 || octets[i] > 255) throw new IllegalArgumentException("电脑地址无效");
        }
        boolean tailnet = octets[0] == 100 && octets[1] >= 64 && octets[1] <= 127;
        boolean lan = octets[0] == 10 || (octets[0] == 172 && octets[1] >= 16 && octets[1] <= 31) || (octets[0] == 192 && octets[1] == 168);
        if (!tailnet && !(direct && lan)) throw new IllegalArgumentException("只允许局域网或 Tailscale 网络地址");
    }

    static boolean isDirectEndpoint(String address) {
        if (address == null) return false;
        try { validateEndpoint(address, true); return true; }
        catch (Exception ignored) { return false; }
    }

    static boolean isTailnetEndpoint(String address) {
        if (address == null) return false;
        try { validateEndpoint(address, false); return true; }
        catch (Exception ignored) { return false; }
    }

    static String normalizeManualEndpoint(String raw, boolean hasFingerprint, boolean allowsEmbedded) {
        String text = raw == null ? "" : raw.trim();
        if (text.isEmpty()) throw new IllegalArgumentException("请输入电脑地址，例如 192.168.1.8:7691");
        if (text.length() > 256) throw new IllegalArgumentException("地址格式无效，请仅填写协议、IP 和端口");
        for (int i = 0; i < text.length(); i++) {
            if (Character.isWhitespace(text.charAt(i))) throw new IllegalArgumentException("地址格式无效，请仅填写协议、IP 和端口");
        }
        String scheme;
        String rest;
        int schemeIdx = text.indexOf("://");
        if (schemeIdx >= 0) {
            scheme = text.substring(0, schemeIdx).toLowerCase(java.util.Locale.ROOT);
            if (!"https".equals(scheme) && !"http".equals(scheme)) {
                throw new IllegalArgumentException("仅支持 https:// 或 http:// 地址");
            }
            rest = text.substring(schemeIdx + 3);
        } else {
            scheme = (hasFingerprint || !allowsEmbedded) ? "https" : "http";
            rest = text;
        }
        if (rest.indexOf('?') < 0 && rest.indexOf('#') < 0) {
            int firstSlash = rest.indexOf('/');
            if (firstSlash >= 0) {
                boolean allSlashes = true;
                for (int i = firstSlash; i < rest.length(); i++) {
                    if (rest.charAt(i) != '/') { allSlashes = false; break; }
                }
                if (allSlashes) rest = rest.substring(0, firstSlash);
            }
        }
        if (rest.indexOf('/') >= 0 || rest.indexOf('?') >= 0 || rest.indexOf('#') >= 0 || rest.indexOf('@') >= 0) {
            throw new IllegalArgumentException("地址格式无效，请仅填写协议、IP 和端口");
        }
        String[] parts = rest.split(":", -1);
        if (parts.length != 2 || parts[0].isEmpty() || parts[1].isEmpty()) {
            throw new IllegalArgumentException("请填写有效端口（1–65535），例如 192.168.1.8:7691");
        }
        int port;
        try {
            port = Integer.parseInt(parts[1]);
        } catch (NumberFormatException e) {
            throw new IllegalArgumentException("请填写有效端口（1–65535），例如 192.168.1.8:7691");
        }
        if (port < 1 || port > 65535 || !Integer.toString(port).equals(parts[1])) {
            throw new IllegalArgumentException("请填写有效端口（1–65535），例如 192.168.1.8:7691");
        }
        String normalized = scheme + "://" + parts[0] + ":" + port;
        if ("https".equals(scheme)) {
            if (!isDirectEndpoint(normalized)) {
                throw new IllegalArgumentException("仅支持局域网私有 IPv4 或 Tailscale 地址（100.64.0.0/10）");
            }
            if (!hasFingerprint) {
                throw new IllegalArgumentException("当前配对缺少证书指纹，无法添加 HTTPS 地址，请先更新连接资料");
            }
            return normalized;
        }
        if (!isTailnetEndpoint(normalized)) {
            throw new IllegalArgumentException("HTTP 仅支持内嵌 Tailscale 地址（100.64.0.0/10），局域网请使用 https://");
        }
        if (!allowsEmbedded) {
            throw new IllegalArgumentException("当前配对未启用内嵌 Tailscale，请使用 https:// 地址");
        }
        return normalized;
    }

    static String routeKind(String address) {
        if (address == null) return "未选择";
        if (address.startsWith("http://")) return "内嵌 Tailscale";
        try {
            String host = new URI(address).getHost();
            if (host != null && host.startsWith("100.")) {
                String[] parts = host.split("\\.", -1);
                if (parts.length == 4) {
                    int second = Integer.parseInt(parts[1]);
                    if (second >= 64 && second <= 127) return "系统 Tailscale";
                }
            }
        } catch (Exception ignored) { }
        return "局域网";
    }

    static String credential() { byte[] bytes = new byte[32]; new SecureRandom().nextBytes(bytes); return hex(bytes); }
    static String hash(String token) throws Exception { return hex(MessageDigest.getInstance("SHA-256").digest(token.getBytes("UTF-8"))); }
    private static String hex(byte[] bytes) { StringBuilder text = new StringBuilder(); for (byte b : bytes) text.append(String.format(java.util.Locale.ROOT, "%02x", b & 255)); return text.toString(); }
}

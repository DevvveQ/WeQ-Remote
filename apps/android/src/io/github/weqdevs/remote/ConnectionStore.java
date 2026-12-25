package io.github.weqdevs.remote;

import android.content.Context;
import android.content.SharedPreferences;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Base64;
import java.security.KeyStore;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import org.json.JSONArray;
import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;
import org.json.JSONObject;

// 凭据只以 Keystore 密钥加密后落盘，禁止备份；不保存二维码和 Auth Key。
final class ConnectionStore {
    private static final String ALIAS = "weq-remote-computer";
    static final int MAX_MANUAL_ENDPOINTS = 8;
    private static SecretKey key() throws Exception {
        KeyStore store = KeyStore.getInstance("AndroidKeyStore"); store.load(null);
        if (store.containsAlias(ALIAS)) return (SecretKey)store.getKey(ALIAS, null);
        KeyGenerator generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore");
        generator.init(new KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build());
        return generator.generateKey();
    }
    static JSONObject computer(String endpoint, String token, String fingerprint, String routes, boolean allowsEmbedded, String enrollment) throws Exception {
        return computer(endpoint, token, fingerprint, routes, allowsEmbedded, enrollment, null, null);
    }

    static JSONObject computer(String endpoint, String token, String fingerprint, String routes, boolean allowsEmbedded, String enrollment, String preferredEndpoint) throws Exception {
        return computer(endpoint, token, fingerprint, routes, allowsEmbedded, enrollment, preferredEndpoint, null);
    }

    static JSONObject computer(String endpoint, String token, String fingerprint, String routes, boolean allowsEmbedded, String enrollment, String preferredEndpoint, List<String> manualEndpoints) throws Exception {
        JSONObject data = new JSONObject().put("endpoint", endpoint).put("token", token).put("fingerprint", fingerprint)
            .put("allowsEmbedded", allowsEmbedded).put("enrollment", validEnrollment(enrollment));
        if (routes != null) data.put("endpoints", new JSONArray(routes));
        if (preferredEndpoint != null && !preferredEndpoint.isEmpty()) data.put("preferredEndpoint", preferredEndpoint);
        if (manualEndpoints != null && !manualEndpoints.isEmpty()) data.put("manualEndpoints", new JSONArray(manualEndpoints));
        return data;
    }

    static boolean hasFingerprint(JSONObject computer) {
        return computer != null && !computer.optString("fingerprint", "").isEmpty();
    }

    static boolean allowsEmbedded(JSONObject computer) {
        if (computer == null) return false;
        if (computer.has("allowsEmbedded")) return computer.optBoolean("allowsEmbedded", false);
        JSONArray routes = computer.optJSONArray("endpoints");
        if (routes != null) {
            for (int i = 0; i < routes.length(); i++) {
                if (routes.optString(i).startsWith("http://")) return true;
            }
            return false;
        }
        return computer.optString("endpoint").startsWith("http://");
    }

    static String validPreferredEndpoint(JSONObject computer) {
        if (computer == null) return null;
        String value = computer.optString("preferredEndpoint", "");
        if (value.isEmpty()) return null;
        if (Invitation.isDirectEndpoint(value) && hasFingerprint(computer)) return value;
        if (Invitation.isTailnetEndpoint(value) && allowsEmbedded(computer)) return value;
        return null;
    }

    static List<String> reportedEndpoints(JSONObject computer) {
        ArrayList<String> list = new ArrayList<>();
        if (computer == null) return list;
        boolean embedded = allowsEmbedded(computer);
        JSONArray routes = computer.optJSONArray("endpoints");
        if (routes != null && routes.length() > 0) {
            for (int i = 0; i < routes.length(); i++) {
                String item = routes.optString(i, "");
                if (item.isEmpty() || (!embedded && item.startsWith("http://")) || list.contains(item)) continue;
                list.add(item);
            }
        } else {
            String primary = computer.optString("endpoint", "");
            if (!primary.isEmpty() && (embedded || !primary.startsWith("http://"))) list.add(primary);
        }
        return list;
    }

    static List<String> manualEndpoints(JSONObject computer) {
        ArrayList<String> list = new ArrayList<>();
        if (computer == null) return list;
        boolean fingerprint = hasFingerprint(computer);
        boolean embedded = allowsEmbedded(computer);
        List<String> reported = reportedEndpoints(computer);
        JSONArray manual = computer.optJSONArray("manualEndpoints");
        if (manual == null) return list;
        for (int i = 0; i < manual.length(); i++) {
            String item = manual.optString(i, "");
            if (item.isEmpty() || reported.contains(item) || list.contains(item)) continue;
            boolean allowed = (Invitation.isDirectEndpoint(item) && fingerprint) || (Invitation.isTailnetEndpoint(item) && embedded);
            if (!allowed) continue;
            list.add(item);
            if (list.size() == MAX_MANUAL_ENDPOINTS) break;
        }
        return list;
    }

    static List<String> availableEndpoints(JSONObject computer) {
        ArrayList<String> list = new ArrayList<>(reportedEndpoints(computer));
        for (String manual : manualEndpoints(computer)) {
            if (!list.contains(manual)) list.add(manual);
        }
        return list;
    }

    static List<String> keepValidManualEndpoints(JSONObject previous, List<String> nextReported, boolean nextHasFingerprint, boolean nextAllowsEmbedded) {
        ArrayList<String> kept = new ArrayList<>();
        if (previous == null) return kept;
        JSONArray manual = previous.optJSONArray("manualEndpoints");
        if (manual == null) return kept;
        for (int i = 0; i < manual.length(); i++) {
            String item = manual.optString(i, "");
            if (item.isEmpty() || kept.contains(item)) continue;
            if (nextReported != null && nextReported.contains(item)) continue;
            boolean allowed = (Invitation.isDirectEndpoint(item) && nextHasFingerprint) || (Invitation.isTailnetEndpoint(item) && nextAllowsEmbedded);
            if (!allowed) continue;
            kept.add(item);
            if (kept.size() == MAX_MANUAL_ENDPOINTS) break;
        }
        return kept;
    }

    static JSONObject addManualEndpoint(JSONObject computer, String endpoint) throws Exception {
        JSONObject updated = new JSONObject(computer.toString());
        List<String> existing = new ArrayList<>(manualEndpoints(updated));
        if (!existing.contains(endpoint)) existing.add(endpoint);
        updated.put("manualEndpoints", new JSONArray(existing));
        return updated;
    }

    static JSONObject removeManualEndpoint(JSONObject computer, String endpoint) throws Exception {
        JSONObject updated = new JSONObject(computer.toString());
        List<String> remaining = new ArrayList<>(manualEndpoints(updated));
        remaining.remove(endpoint);
        if (remaining.isEmpty()) updated.remove("manualEndpoints");
        else updated.put("manualEndpoints", new JSONArray(remaining));
        if (endpoint.equals(updated.optString("preferredEndpoint", ""))) {
            updated.remove("preferredEndpoint");
        }
        return updated;
    }

    static String validEnrollment(String name) { return name != null && name.matches("enrolled-[a-f0-9]{64}") ? name : null; }
    static String id(JSONObject computer) { return computer.optString("token"); }
    static String label(JSONObject computer) {
        String name = computer.optString("name");
        return name.isEmpty() ? address(computer) : name;
    }
    static String address(JSONObject computer) {
        try { return new java.net.URI(computer.getString("endpoint")).getAuthority(); }
        catch (Exception ignored) { return "电脑"; }
    }

    static final class Catalog {
        final List<JSONObject> computers;
        final String selected;

        Catalog() { this(Collections.emptyList(), null); }
        private Catalog(List<JSONObject> computers, String selected) {
            this.computers = Collections.unmodifiableList(computers);
            this.selected = selected;
        }
        JSONObject current() {
            for (JSONObject computer : computers) if (id(computer).equals(selected)) return computer;
            return null;
        }
        Catalog select(String id) throws Exception {
            for (JSONObject computer : computers) if (id(computer).equals(id)) return new Catalog(computers, id);
            throw new Exception("电脑已移除");
        }
        Catalog save(JSONObject computer, boolean select) {
            ArrayList<JSONObject> updated = new ArrayList<>(computers);
            String id = id(computer);
            for (int i = 0; i < updated.size(); i++) {
                if (id(updated.get(i)).equals(id)) {
                    updated.set(i, computer);
                    return new Catalog(updated, select ? id : selected);
                }
            }
            updated.add(computer);
            return new Catalog(updated, select || selected == null ? id : selected);
        }
        Catalog removeSelected() {
            ArrayList<JSONObject> updated = new ArrayList<>(computers);
            updated.removeIf(computer -> id(computer).equals(selected));
            return new Catalog(updated, updated.isEmpty() ? null : id(updated.get(0)));
        }
        JSONObject matching(Invitation invitation) {
            if (invitation.fingerprint == null) return null;
            JSONObject match = null;
            boolean ambiguous = false;
            for (JSONObject computer : computers) {
                String pin = computer.optString("fingerprint");
                if (!invitation.fingerprint.equals(pin)) continue;
                if (id(computer).equals(selected)) return computer;
                if (match != null) ambiguous = true;
                match = computer;
            }
            return ambiguous ? null : match;
        }
        static Catalog decode(JSONObject data, String legacyEnrollment) throws Exception {
            if (!data.has("computers")) {
                if (!id(data).matches("[a-f0-9]{64}")) throw new Exception("电脑凭据损坏");
                return new Catalog().save(data.put("enrollment", validEnrollment(legacyEnrollment)), true);
            }
            JSONArray entries = data.getJSONArray("computers");
            ArrayList<JSONObject> computers = new ArrayList<>();
            java.util.HashSet<String> ids = new java.util.HashSet<>();
            for (int i = 0; i < entries.length(); i++) {
                JSONObject computer = entries.optJSONObject(i);
                if (computer == null) continue;
                String id = id(computer);
                if (!id.matches("[a-f0-9]{64}") || !ids.add(id)) continue;
                computers.add(computer);
            }
            if (entries.length() > 0 && computers.isEmpty()) throw new Exception("电脑凭据损坏");
            String selected = data.has("selected") && !data.isNull("selected") ? data.optString("selected", null) : null;
            if (computers.isEmpty()) selected = null;
            else if (selected == null || !ids.contains(selected)) selected = id(computers.get(0));
            return new Catalog(computers, selected);
        }
    }

    private static SharedPreferences preferences(Context context) {
        return context.getSharedPreferences("connection", Context.MODE_PRIVATE);
    }

    static void save(Context context, Catalog catalog) throws Exception {
        JSONObject data = new JSONObject().put("computers", new JSONArray(catalog.computers)).put("selected", catalog.selected);
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding"); cipher.init(Cipher.ENCRYPT_MODE, key());
        String value = Base64.encodeToString(cipher.getIV(), Base64.NO_WRAP) + ":" + Base64.encodeToString(cipher.doFinal(data.toString().getBytes(StandardCharsets.UTF_8)), Base64.NO_WRAP);
        if (!preferences(context).edit().putString("computer", value).commit()) throw new Exception("无法保存电脑凭据");
    }
    static Catalog load(Context context, String legacyEnrollment) throws Exception {
        String value = preferences(context).getString("computer", null);
        if (value == null) return new Catalog();
        String[] parts = value.split(":", -1);
        if (parts.length != 2) throw new Exception("电脑凭据损坏");
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.DECRYPT_MODE, key(), new GCMParameterSpec(128, Base64.decode(parts[0], Base64.NO_WRAP)));
        return Catalog.decode(new JSONObject(new String(cipher.doFinal(Base64.decode(parts[1], Base64.NO_WRAP)), StandardCharsets.UTF_8)), legacyEnrollment);
    }
    static JSONObject load(Context context) throws Exception { return load(context, null).current(); }
    static void delete(Context context) { preferences(context).edit().remove("computer").commit(); }
}

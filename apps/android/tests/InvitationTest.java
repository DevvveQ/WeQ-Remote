package io.github.weqdevs.remote;

public final class InvitationTest {
    public static void main(String[] args) throws Exception {
        String secret = new String(new char[64]).replace('\0', 'a');
        String prefix = "weq-remote://pair?v=1&endpoint=";
        String suffix = "&invitation=" + secret;
        Invitation valid = Invitation.parse(prefix + "http%3A%2F%2F100.64.0.1%3A7691" + suffix);
        require(valid.endpoint.equals("http://100.64.0.1:7691"), "valid invitation");
        for (String endpoint : new String[]{"http://127.0.0.1:7691", "http://100.128.0.1:80", "http://example.com:80", "http://user@100.64.0.1:80", "http://100.64.0.1:0", "http://100.64.0.1:80/path"}) {
            reject(prefix + java.net.URLEncoder.encode(endpoint, "UTF-8") + suffix);
        }
        reject(prefix + "http%3A%2F%2F100.64.0.1%3A7691" + suffix + "&v=1");
        reject("https://example.com");
        String authKey = "tskey-auth-" + new String(new char[40]).replace('\0', 'k');
        String bootstrap = (prefix + "http%3A%2F%2F100.64.0.1%3A7691" + suffix).replace("v=1", "v=2") + "&authKey=" + authKey + "&expiresAt=" + (System.currentTimeMillis() + 120000);
        Invitation enrollment = Invitation.parse(bootstrap);
        require(authKey.equals(enrollment.authKey) && enrollment.expiresAt > System.currentTimeMillis(), "v2 enrollment invitation");
        reject(bootstrap.replace(authKey, "tskey-api-invalid"));
        reject(bootstrap.replace("v=2", "v=1"));
        reject(bootstrap + "&authKey=" + authKey);
        require(authKey.equals(Invitation.parse(bootstrap.replaceAll("expiresAt=[0-9]+", "expiresAt=" + (System.currentTimeMillis() - 120000))).authKey), "v2 tolerates slight slow desktop clock");
        require(authKey.equals(Invitation.parse(bootstrap.replaceAll("expiresAt=[0-9]+", "expiresAt=" + (System.currentTimeMillis() + 300000))).authKey), "v2 tolerates slight fast desktop clock");
        reject(bootstrap.replaceAll("expiresAt=[0-9]+", "expiresAt=" + (System.currentTimeMillis() - 900000)));
        reject(bootstrap.replaceAll("expiresAt=[0-9]+", "expiresAt=" + (System.currentTimeMillis() + 3600000)));
        reject(bootstrap.replace("&authKey=" + authKey, "&control=http%3A%2F%2Fevil.invalid"));
        reject(bootstrap.replace(authKey, authKey + "%0A"));
        String direct = "weq-remote://pair?v=3&endpoint=https%3A%2F%2F192.168.1.8%3A7691" + suffix + "&fingerprint=" + secret;
        require(secret.equals(Invitation.parse(direct).fingerprint), "direct pinned TLS invitation");
        reject(direct.replace("https", "http"));
        reject(direct.replace("192.168.1.8", "8.8.8.8"));
        reject(direct.replace("fingerprint=" + secret, "fingerprint=bad"));
        reject(direct + "&fingerprint=" + secret);
        String multi = direct.replace("v=3", "v=4") + "&endpoint=http%3A%2F%2F100.64.0.1%3A7691&endpoint=https%3A%2F%2F100.64.0.1%3A7692";
        require(Invitation.parse(multi).endpoints.size() == 3, "v4 keeps all connection routes");
        String multiKey = multi + "&authKey=" + authKey + "&expiresAt=" + (System.currentTimeMillis() + 120000);
        require(authKey.equals(Invitation.parse(multiKey).authKey), "v4 enrollment");
        reject(multi + "&endpoint=https%3A%2F%2F192.168.1.8%3A7691");
        reject(multi.replace("100.64.0.1", "8.8.8.8"));
        reject(multi.replace("v=4", "v=3"));
        reject(multi + "&unknown=x");
        reject(multiKey.replaceAll("expiresAt=[0-9]+", "expiresAt=1000000000000"));
        String a = Invitation.credential(), b = Invitation.credential();
        require(a.matches("[a-f0-9]{64}") && !a.equals(b), "random credential");
        require(Invitation.hash(a).length() == 64, "credential hash");
        require(Invitation.hash("test").equals("9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"), "desktop hash convention");
        String payload = multiKey;
        com.google.zxing.common.BitMatrix qr = new com.google.zxing.qrcode.QRCodeWriter().encode(payload, com.google.zxing.BarcodeFormat.QR_CODE, 300, 300);
        int[] pixels = new int[90000];
        for (int y = 0; y < 300; y++) for (int x = 0; x < 300; x++) pixels[y * 300 + x] = qr.get(x, y) ? 0xff000000 : 0xffffffff;
        com.google.zxing.BinaryBitmap bitmap = new com.google.zxing.BinaryBitmap(new com.google.zxing.common.HybridBinarizer(new com.google.zxing.RGBLuminanceSource(300, 300, pixels)));
        String decoded = new com.google.zxing.MultiFormatReader().decode(bitmap).getText();
        require(Invitation.parse(decoded).endpoints.size() == 3, "real v4 QR decode");
        if (args.length == 1) {
            java.awt.image.BufferedImage image = javax.imageio.ImageIO.read(new java.io.File(args[0]));
            int[] original = image.getRGB(0, 0, image.getWidth(), image.getHeight(), null, 0, image.getWidth());
            com.google.zxing.BinaryBitmap desktop = new com.google.zxing.BinaryBitmap(new com.google.zxing.common.HybridBinarizer(new com.google.zxing.RGBLuminanceSource(image.getWidth(), image.getHeight(), original)));
            Invitation actual = Invitation.parse(new com.google.zxing.MultiFormatReader().decode(desktop).getText());
            require(actual.multiRoute && actual.endpoints.size() == 8 && actual.authKey != null, "desktop runtime maximum-route QR decode");
        }
        require(Invitation.isDirectEndpoint("https://192.168.1.8:7692"), "direct LAN endpoint");
        require(Invitation.isDirectEndpoint("https://100.64.0.1:7692"), "direct tailnet endpoint");
        require(!Invitation.isDirectEndpoint("http://100.64.0.1:7691"), "embedded is not direct");
        require(Invitation.isTailnetEndpoint("http://100.64.0.1:7691"), "embedded tailnet endpoint");
        require("局域网".equals(Invitation.routeKind("https://192.168.1.8:7692")), "LAN label");
        require("局域网".equals(Invitation.routeKind("https://172.16.0.2:7692")), "172.16 LAN label");
        require("系统 Tailscale".equals(Invitation.routeKind("https://100.64.0.1:7692")), "system tailscale label");
        require("内嵌 Tailscale".equals(Invitation.routeKind("http://100.64.0.1:7691")), "embedded tailscale label");

        // 手动添加地址归一化与校验
        require("https://192.168.1.8:7691".equals(Invitation.normalizeManualEndpoint(" 192.168.1.8:7691 ", true, true)), "manual LAN default https");
        require("https://100.64.0.10:7692".equals(Invitation.normalizeManualEndpoint("HTTPS://100.64.0.10:7692/", true, false)), "manual system tailscale trailing slash");
        require("http://100.64.0.10:7691".equals(Invitation.normalizeManualEndpoint("HTTP://100.64.0.10:7691/", false, true)), "manual embedded http");
        require("http://100.64.0.10:7691".equals(Invitation.normalizeManualEndpoint("100.64.0.10:7691", false, true)), "manual embedded default http when no fingerprint");
        rejectManual("   ", true, true);
        rejectManual("ftp://192.168.1.8:7691", true, true);
        rejectManual("192.168.1.8", true, true);
        rejectManual("192.168.1.8:0", true, true);
        rejectManual("192.168.1.8:70000", true, true);
        rejectManual("https://192.168.1.8:7691/path", true, true);
        rejectManual("https://user@192.168.1.8:7691", true, true);
        rejectManual("https://8.8.8.8:7691", true, true);
        rejectManual("https://127.0.0.1:7691", true, true);
        rejectManual("https://192.168.1.8:7691", false, true);
        rejectManual("http://192.168.1.8:7691", true, true);
        rejectManual("http://100.64.0.10:7691", true, false);

        // 相册二维码解码（单码、反色深底、多码择优、非 WeQ 码、空白图）
        QrCodeDecoder.DecodeResult decodedSingle = QrCodeDecoder.decodePixels(pixels, 300, 300);
        require(decodedSingle.ok() && payload.equals(decodedSingle.invitation), "album QR single decode");

        int[] inverted = new int[pixels.length];
        for (int i = 0; i < pixels.length; i++) inverted[i] = pixels[i] == 0xff000000 ? 0xffffffff : 0xff000000;
        QrCodeDecoder.DecodeResult decodedInverted = QrCodeDecoder.decodePixels(inverted, 300, 300);
        require(decodedInverted.ok() && payload.equals(decodedInverted.invitation), "album QR inverted decode");

        com.google.zxing.common.BitMatrix otherQr = new com.google.zxing.qrcode.QRCodeWriter().encode("https://example.com/other", com.google.zxing.BarcodeFormat.QR_CODE, 300, 300);
        int multiWidth = 680, multiHeight = 360;
        int[] multiPixels = new int[multiWidth * multiHeight];
        java.util.Arrays.fill(multiPixels, 0xffffffff);
        for (int y = 0; y < 300; y++) {
            for (int x = 0; x < 300; x++) {
                multiPixels[(y + 30) * multiWidth + (x + 20)] = otherQr.get(x, y) ? 0xff000000 : 0xffffffff;
                multiPixels[(y + 30) * multiWidth + (x + 360)] = qr.get(x, y) ? 0xff000000 : 0xffffffff;
            }
        }
        QrCodeDecoder.DecodeResult decodedMulti = QrCodeDecoder.decodePixels(multiPixels, multiWidth, multiHeight);
        require(decodedMulti.ok() && payload.equals(decodedMulti.invitation), "album QR multi-code picks WeQ invitation");

        int[] nonWeqPixels = new int[90000];
        for (int y = 0; y < 300; y++) for (int x = 0; x < 300; x++) nonWeqPixels[y * 300 + x] = otherQr.get(x, y) ? 0xff000000 : 0xffffffff;
        QrCodeDecoder.DecodeResult nonWeqResult = QrCodeDecoder.decodePixels(nonWeqPixels, 300, 300);
        require(!nonWeqResult.ok() && nonWeqResult.error.contains("不是有效的 WeQ Remote 配对码"), "album QR rejects non-WeQ code");

        int[] blank = new int[100 * 100];
        java.util.Arrays.fill(blank, 0xffffffff);
        QrCodeDecoder.DecodeResult blankResult = QrCodeDecoder.decodePixels(blank, 100, 100);
        require(!blankResult.ok() && blankResult.error.contains("未在图片中识别到二维码"), "album QR reports missing code");

        System.out.println("Invitation tests passed: parsing, destination, duplicates, random credential, SHA-256, real QR decode, manual endpoints, album QR decoder");
    }
    private static void reject(String link) throws Exception { try { Invitation.parse(link); } catch (Exception expected) { return; } throw new AssertionError("unsafe invitation accepted"); }
    private static void rejectManual(String raw, boolean hasPin, boolean allowsEmbedded) { try { Invitation.normalizeManualEndpoint(raw, hasPin, allowsEmbedded); } catch (IllegalArgumentException expected) { return; } throw new AssertionError("unsafe manual endpoint accepted: " + raw); }
    private static void require(boolean condition, String message) { if (!condition) throw new AssertionError(message); }
}

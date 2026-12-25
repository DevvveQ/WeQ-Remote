package io.github.weqdevs.remote;

import com.google.zxing.BarcodeFormat;
import com.google.zxing.BinaryBitmap;
import com.google.zxing.DecodeHintType;
import com.google.zxing.LuminanceSource;
import com.google.zxing.RGBLuminanceSource;
import com.google.zxing.common.GlobalHistogramBinarizer;
import com.google.zxing.common.HybridBinarizer;
import com.google.zxing.multi.qrcode.QRCodeMultiReader;
import com.google.zxing.qrcode.QRCodeReader;
import java.util.ArrayList;
import java.util.Collections;
import java.util.EnumMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;

final class QrCodeDecoder {
    static final class DecodeResult {
        final String invitation;
        final String error;
        final boolean foundQr;

        private DecodeResult(String invitation, String error, boolean foundQr) {
            this.invitation = invitation;
            this.error = error;
            this.foundQr = foundQr;
        }

        boolean ok() {
            return invitation != null;
        }

        static DecodeResult ok(String invitation) {
            return new DecodeResult(invitation, null, true);
        }

        static DecodeResult fail(String error) {
            return new DecodeResult(null, error, false);
        }

        static DecodeResult failWithQr(String error) {
            return new DecodeResult(null, error, true);
        }
    }

    static DecodeResult decodePixels(int[] pixels, int width, int height) {
        if (pixels == null || width <= 0 || height <= 0 || pixels.length < width * height) {
            return DecodeResult.fail("无法读取所选图片，请重试");
        }
        Map<DecodeHintType, Object> hints = new EnumMap<>(DecodeHintType.class);
        hints.put(DecodeHintType.TRY_HARDER, Boolean.TRUE);
        hints.put(DecodeHintType.POSSIBLE_FORMATS, Collections.singletonList(BarcodeFormat.QR_CODE));
        hints.put(DecodeHintType.CHARACTER_SET, "UTF-8");

        LuminanceSource source = new RGBLuminanceSource(width, height, pixels);
        LinkedHashSet<String> allPayloads = new LinkedHashSet<>();

        collectPayloads(source, hints, allPayloads);
        DecodeResult firstPass = pickInvitation(new ArrayList<>(allPayloads));
        if (firstPass != null && firstPass.ok()) {
            return firstPass;
        }

        // 兼容深色背景反色二维码
        collectPayloads(source.invert(), hints, allPayloads);
        DecodeResult secondPass = pickInvitation(new ArrayList<>(allPayloads));
        if (secondPass != null) {
            return secondPass;
        }

        return firstPass != null ? firstPass : DecodeResult.fail("未在图片中识别到二维码，请确认图片清晰且包含完整配对码");
    }

    private static void collectPayloads(LuminanceSource source, Map<DecodeHintType, Object> hints, LinkedHashSet<String> out) {
        int before = out.size();
        QRCodeMultiReader multi = new QRCodeMultiReader();
        try {
            com.google.zxing.Result[] results = multi.decodeMultiple(new BinaryBitmap(new HybridBinarizer(source)), hints);
            addResults(results, out);
        } catch (Exception ignored) { } finally {
            multi.reset();
        }
        try {
            com.google.zxing.Result[] results = multi.decodeMultiple(new BinaryBitmap(new GlobalHistogramBinarizer(source)), hints);
            addResults(results, out);
        } catch (Exception ignored) { } finally {
            multi.reset();
        }
        if (out.size() > before) return;
        QRCodeReader single = new QRCodeReader();
        try {
            addResult(single.decode(new BinaryBitmap(new HybridBinarizer(source)), hints), out);
        } catch (Exception ignored) { } finally {
            single.reset();
        }
        if (out.size() > before) return;
        try {
            addResult(single.decode(new BinaryBitmap(new GlobalHistogramBinarizer(source)), hints), out);
        } catch (Exception ignored) { } finally {
            single.reset();
        }
    }

    private static void addResults(com.google.zxing.Result[] results, LinkedHashSet<String> out) {
        if (results == null) return;
        for (com.google.zxing.Result item : results) {
            addResult(item, out);
        }
    }

    private static void addResult(com.google.zxing.Result result, LinkedHashSet<String> out) {
        if (result == null || result.getText() == null) return;
        String trimmed = result.getText().trim();
        if (!trimmed.isEmpty()) out.add(trimmed);
    }

    static DecodeResult pickInvitation(List<String> payloads) {
        if (payloads == null || payloads.isEmpty()) return null;
        for (String payload : payloads) {
            try {
                Invitation.parse(payload);
                return DecodeResult.ok(payload);
            } catch (Exception ignored) { }
        }
        for (String payload : payloads) {
            if (payload.toLowerCase(Locale.ROOT).startsWith("weq-remote://")) {
                try {
                    Invitation.parse(payload);
                    return DecodeResult.ok(payload);
                } catch (Exception e) {
                    String msg = e.getMessage();
                    return DecodeResult.failWithQr(msg == null || msg.isEmpty() ? "配对链接无效，请重新生成二维码" : msg);
                }
            }
        }
        return DecodeResult.failWithQr("图片中的二维码不是有效的 WeQ Remote 配对码");
    }
}

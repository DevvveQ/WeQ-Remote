package io.github.weqdevs.remote;

import android.Manifest;
import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Color;
import android.graphics.drawable.GradientDrawable;
import android.hardware.Camera;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.provider.MediaStore;
import android.view.Gravity;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.View;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.TextView;
import android.widget.Toast;
import com.google.zxing.BinaryBitmap;
import com.google.zxing.MultiFormatReader;
import com.google.zxing.PlanarYUVLuminanceSource;
import com.google.zxing.common.HybridBinarizer;
import java.io.InputStream;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

@SuppressWarnings("deprecation")
public final class ScannerActivity extends Activity implements SurfaceHolder.Callback {
    private static final int REQUEST_CAMERA = 1;
    private static final int REQUEST_PICK_IMAGE = 2;
    private static final int INITIAL_MAX_DIM = 1600;
    private static final int HIGH_RES_MAX_DIM = 3200;

    private Camera camera;
    private SurfaceView preview;
    private LinearLayout fallbackView;
    private TextView fallbackMessage;
    private final ExecutorService decoder = Executors.newSingleThreadExecutor();
    private volatile boolean decoding, stopped;
    private long lastFrame;

    static Intent buildImagePickerIntent(Context context) {
        if (Build.VERSION.SDK_INT >= 33) {
            Intent picker = new Intent(MediaStore.ACTION_PICK_IMAGES);
            picker.setType("image/*");
            if (picker.resolveActivity(context.getPackageManager()) != null) {
                return picker;
            }
        }
        Intent open = new Intent(Intent.ACTION_OPEN_DOCUMENT);
        open.addCategory(Intent.CATEGORY_OPENABLE);
        open.setType("image/*");
        return open;
    }

    static QrCodeDecoder.DecodeResult decodeUri(Context context, Uri uri) {
        if (uri == null) return QrCodeDecoder.DecodeResult.fail("未选择图片");
        int[] bounds = readImageBounds(context, uri);
        if (bounds == null) return QrCodeDecoder.DecodeResult.fail("无法读取所选图片，请重试");
        int maxDim = Math.max(bounds[0], bounds[1]);

        QrCodeDecoder.DecodeResult first = decodeScaled(context, uri, maxDim, INITIAL_MAX_DIM);
        if (first.ok()) return first;

        if (maxDim > INITIAL_MAX_DIM) {
            QrCodeDecoder.DecodeResult second = decodeScaled(context, uri, maxDim, HIGH_RES_MAX_DIM);
            if (second.ok()) return second;
            // 若首轮已识别出非 WeQ 或过期/无效的配对二维码，保留更精确的报错，不被二轮未识别或 OOM 覆盖。
            if (first.foundQr) return first;
            return second;
        }
        return first;
    }

    private static int[] readImageBounds(Context context, Uri uri) {
        try (InputStream stream = context.getContentResolver().openInputStream(uri)) {
            if (stream == null) return null;
            BitmapFactory.Options opts = new BitmapFactory.Options();
            opts.inJustDecodeBounds = true;
            BitmapFactory.decodeStream(stream, null, opts);
            if (opts.outWidth <= 0 || opts.outHeight <= 0) return null;
            return new int[]{opts.outWidth, opts.outHeight};
        } catch (Exception ignored) {
            return null;
        }
    }

    private static QrCodeDecoder.DecodeResult decodeScaled(Context context, Uri uri, int originalMaxDim, int targetMaxDim) {
        Bitmap bitmap = null;
        try (InputStream stream = context.getContentResolver().openInputStream(uri)) {
            if (stream == null) return QrCodeDecoder.DecodeResult.fail("无法读取所选图片，请重试");
            BitmapFactory.Options opts = new BitmapFactory.Options();
            opts.inPreferredConfig = Bitmap.Config.ARGB_8888;
            int sample = 1;
            while (originalMaxDim / sample > targetMaxDim) {
                sample *= 2;
            }
            opts.inSampleSize = sample;
            bitmap = BitmapFactory.decodeStream(stream, null, opts);
            if (bitmap == null) return QrCodeDecoder.DecodeResult.fail("无法读取所选图片，请重试");
            int width = bitmap.getWidth();
            int height = bitmap.getHeight();
            int[] pixels = new int[width * height];
            bitmap.getPixels(pixels, 0, width, 0, 0, width, height);
            bitmap.recycle();
            bitmap = null;
            return QrCodeDecoder.decodePixels(pixels, width, height);
        } catch (OutOfMemoryError oom) {
            return QrCodeDecoder.DecodeResult.fail("图片尺寸过大，请换一张或裁剪后重试");
        } catch (Exception ignored) {
            return QrCodeDecoder.DecodeResult.fail("无法读取所选图片，请重试");
        } finally {
            if (bitmap != null && !bitmap.isRecycled()) {
                bitmap.recycle();
            }
        }
    }

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(Color.BLACK);

        preview = new SurfaceView(this);
        root.addView(preview, new FrameLayout.LayoutParams(-1, -1));
        preview.getHolder().addCallback(this);

        fallbackView = new LinearLayout(this);
        fallbackView.setOrientation(LinearLayout.VERTICAL);
        fallbackView.setGravity(Gravity.CENTER);
        fallbackView.setPadding(dp(32), dp(32), dp(32), dp(32));
        fallbackView.setBackgroundColor(Color.rgb(18, 20, 22));
        fallbackView.setVisibility(View.GONE);
        fallbackMessage = new TextView(this);
        fallbackMessage.setText("相机不可用，可从相册选择二维码图片");
        fallbackMessage.setTextColor(Color.WHITE);
        fallbackMessage.setTextSize(15);
        fallbackMessage.setGravity(Gravity.CENTER);
        fallbackView.addView(fallbackMessage, new LinearLayout.LayoutParams(-1, -2));
        Button fallbackPick = pillButton("从相册选择", Color.rgb(38, 128, 235));
        fallbackPick.setOnClickListener(v -> launchPhotoPicker());
        LinearLayout.LayoutParams pickParams = new LinearLayout.LayoutParams(-2, dp(48));
        pickParams.topMargin = dp(16);
        fallbackView.addView(fallbackPick, pickParams);
        Button fallbackBack = pillButton("返回", Color.argb(140, 255, 255, 255));
        fallbackBack.setTextColor(Color.BLACK);
        fallbackBack.setOnClickListener(v -> finish());
        LinearLayout.LayoutParams backParams = new LinearLayout.LayoutParams(-2, dp(44));
        backParams.topMargin = dp(10);
        fallbackView.addView(fallbackBack, backParams);
        root.addView(fallbackView, new FrameLayout.LayoutParams(-1, -1));

        LinearLayout topBar = new LinearLayout(this);
        topBar.setOrientation(LinearLayout.HORIZONTAL);
        topBar.setGravity(Gravity.CENTER_VERTICAL);
        topBar.setPadding(dp(16), dp(12), dp(16), dp(12));
        Button cancel = pillButton("取消", Color.argb(150, 0, 0, 0));
        cancel.setOnClickListener(v -> finish());
        topBar.addView(cancel, new LinearLayout.LayoutParams(-2, dp(40)));
        View spacer = new View(this);
        topBar.addView(spacer, new LinearLayout.LayoutParams(0, 1, 1));
        Button album = pillButton("相册", Color.argb(150, 0, 0, 0));
        album.setContentDescription("从相册选择二维码");
        album.setOnClickListener(v -> launchPhotoPicker());
        topBar.addView(album, new LinearLayout.LayoutParams(-2, dp(40)));
        FrameLayout.LayoutParams barParams = new FrameLayout.LayoutParams(-1, -2, Gravity.TOP);
        root.addView(topBar, barParams);

        root.setOnApplyWindowInsetsListener((view, insets) -> {
            android.graphics.Rect bars = new android.graphics.Rect();
            if (Build.VERSION.SDK_INT >= 30) {
                bars = WindowInsetsHelper.webInsets(insets);
            } else {
                bars.set(insets.getSystemWindowInsetLeft(), insets.getSystemWindowInsetTop(),
                    insets.getSystemWindowInsetRight(), insets.getSystemWindowInsetBottom());
            }
            topBar.setPadding(dp(16) + bars.left, dp(12) + bars.top, dp(16) + bars.right, dp(12));
            return insets;
        });

        setContentView(root);
        root.requestApplyInsets();

        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(new String[]{Manifest.permission.CAMERA}, REQUEST_CAMERA);
        }
    }

    private Button pillButton(String label, int fill) {
        Button button = new Button(this);
        button.setText(label);
        button.setAllCaps(false);
        button.setTextColor(Color.WHITE);
        button.setTextSize(14);
        button.setMinWidth(0);
        button.setMinimumWidth(0);
        button.setMinHeight(0);
        button.setMinimumHeight(0);
        button.setPadding(dp(16), 0, dp(16), 0);
        GradientDrawable bg = new GradientDrawable();
        bg.setColor(fill);
        bg.setCornerRadius(dp(20));
        button.setBackground(bg);
        return button;
    }

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }

    private void launchPhotoPicker() {
        try {
            startActivityForResult(buildImagePickerIntent(this), REQUEST_PICK_IMAGE);
        } catch (Exception e) {
            Toast.makeText(this, "未找到可用的相册或图片选择器", Toast.LENGTH_LONG).show();
        }
    }

    private void showCameraFallback(String message) {
        fallbackMessage.setText(message);
        fallbackView.setVisibility(View.VISIBLE);
    }

    @Override public void surfaceCreated(SurfaceHolder holder) { open(); }
    @Override public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) { }
    @Override public void surfaceDestroyed(SurfaceHolder holder) { close(); }
    @Override protected void onPause() { stopped = true; close(); super.onPause(); }
    @Override protected void onResume() { super.onResume(); stopped = false; if (preview.getHolder().getSurface().isValid()) open(); }
    @Override protected void onDestroy() { decoder.shutdownNow(); super.onDestroy(); }

    @Override public void onRequestPermissionsResult(int request, String[] permissions, int[] result) {
        super.onRequestPermissionsResult(request, permissions, result);
        if (request == REQUEST_CAMERA) {
            if (result.length > 0 && result[0] == PackageManager.PERMISSION_GRANTED) {
                fallbackView.setVisibility(View.GONE);
                open();
            } else {
                showCameraFallback("未获得相机权限，可从相册选择二维码图片或返回粘贴链接");
            }
        }
    }

    @Override protected void onActivityResult(int request, int result, Intent data) {
        super.onActivityResult(request, result, data);
        if (request != REQUEST_PICK_IMAGE || result != RESULT_OK || data == null || data.getData() == null) return;
        final Uri uri = data.getData();
        decoder.execute(() -> {
            QrCodeDecoder.DecodeResult decoded = decodeUri(getApplicationContext(), uri);
            runOnUiThread(() -> {
                if (isFinishing() || isDestroyed()) return;
                if (decoded.ok()) {
                    stopped = true;
                    setResult(RESULT_OK, new Intent().putExtra("invitation", decoded.invitation));
                    finish();
                } else {
                    Toast.makeText(this, decoded.error, Toast.LENGTH_LONG).show();
                }
            });
        });
    }

    private void open() {
        if (camera != null || stopped || checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED || !preview.getHolder().getSurface().isValid()) return;
        try {
            camera = Camera.open();
            Camera.Parameters parameters = camera.getParameters();
            for (Camera.Size size : parameters.getSupportedPreviewSizes()) if (size.width == 1280 && size.height == 720) { parameters.setPreviewSize(size.width, size.height); break; }
            if (parameters.getSupportedFocusModes().contains(Camera.Parameters.FOCUS_MODE_CONTINUOUS_PICTURE)) parameters.setFocusMode(Camera.Parameters.FOCUS_MODE_CONTINUOUS_PICTURE);
            camera.setParameters(parameters); camera.setDisplayOrientation(90); camera.setPreviewDisplay(preview.getHolder());
            fallbackView.setVisibility(View.GONE);
            camera.setPreviewCallback((bytes, source) -> {
                long now = android.os.SystemClock.elapsedRealtime();
                if (decoding || stopped || now - lastFrame < 400) return;
                decoding = true; lastFrame = now;
                Camera.Size size = source.getParameters().getPreviewSize(); byte[] copy = bytes.clone();
                decoder.execute(() -> {
                    MultiFormatReader reader = new MultiFormatReader();
                    try {
                        PlanarYUVLuminanceSource image = new PlanarYUVLuminanceSource(copy, size.width, size.height, 0, 0, size.width, size.height, false);
                        String text = reader.decode(new BinaryBitmap(new HybridBinarizer(image))).getText();
                        Invitation.parse(text);
                        runOnUiThread(() -> { if (!stopped) { stopped = true; setResult(RESULT_OK, new Intent().putExtra("invitation", text)); finish(); } });
                    } catch (Exception ignored) { }
                    finally { reader.reset(); decoding = false; }
                });
            });
            camera.startPreview();
        } catch (Exception e) {
            close();
            showCameraFallback("相机不可用，可从相册选择二维码图片或返回粘贴链接");
        }
    }
    private void close() { if (camera != null) { camera.setPreviewCallback(null); camera.stopPreview(); camera.release(); camera = null; } }
}

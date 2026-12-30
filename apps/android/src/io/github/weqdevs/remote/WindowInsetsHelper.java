package io.github.weqdevs.remote;

import android.graphics.Rect;
import android.os.Build;
import android.view.View;
import android.view.WindowInsets;
import java.util.List;

final class WindowInsetsHelper {
    private WindowInsetsHelper() { }

    interface KeyboardBridge {
        boolean isManaged();
        default int managedEpoch() { return 0; }
        default double zoomScale() { return 1.0; }
        void onKeyboard(String phase, double heightCss, double targetCss, double safeBottomCss);
    }

    @SuppressWarnings("deprecation")
    static Rect contentInsets(WindowInsets insets) {
        if (Build.VERSION.SDK_INT >= 30) return Api30.contentInsets(insets);
        // 旧系统沿用 adjustResize 和系统窗口 inset，不加载 API 30 的类型。
        return new Rect(insets.getSystemWindowInsetLeft(), insets.getSystemWindowInsetTop(),
            insets.getSystemWindowInsetRight(), insets.getSystemWindowInsetBottom());
    }

    @android.annotation.TargetApi(30)
    static Rect webInsets(WindowInsets insets) {
        android.graphics.Insets bars = insets.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout() | WindowInsets.Type.ime());
        return new Rect(bars.left, bars.top, bars.right, bars.bottom);
    }

    static void attachWebKeyboard(View shell, boolean applyBaseInsets, KeyboardBridge bridge) {
        if (Build.VERSION.SDK_INT >= 30) Api30WebKeyboard.attach(shell, applyBaseInsets, bridge);
    }

    @android.annotation.TargetApi(30)
    private static final class Api30 {
        static Rect contentInsets(WindowInsets insets) {
            android.graphics.Insets bars = insets.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.ime());
            return new Rect(bars.left, bars.top, bars.right, bars.bottom);
        }
    }

    @android.annotation.TargetApi(30)
    private static final class Api30WebKeyboard {
        static void attach(View shell, boolean applyBaseInsets, KeyboardBridge bridge) {
            final int[] state = new int[3]; // [0]: animating(0/1), [1]: lastImeBottom, [2]: targetImeBottom
            final double[] lastSettle = new double[]{ Double.NaN, Double.NaN }; // [0]: imeCss, [1]: safeBottomCss
            final int[] lastEpoch = new int[]{ -1 };
            final boolean[] hasSentSettle = new boolean[]{ false };
            final Rect basePadding = new Rect();
            final float density = Math.max(0.1f, shell.getResources().getDisplayMetrics().density);

            shell.setOnApplyWindowInsetsListener((view, insets) -> {
                android.graphics.Insets base = insets.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
                android.graphics.Insets ime = insets.getInsets(WindowInsets.Type.ime());
                basePadding.set(base.left, base.top, base.right, base.bottom);
                boolean managed = bridge.isManaged();
                int epoch = bridge.managedEpoch();
                double effectiveDensity = density * safeZoomScale(bridge.zoomScale());
                double safeBottomCss = applyBaseInsets ? 0 : (base.bottom / effectiveDensity);

                if (applyBaseInsets) {
                    int bottom = managed ? base.bottom : (state[0] == 1 ? Math.max(base.bottom, state[1]) : Math.max(base.bottom, ime.bottom));
                    view.setPadding(base.left, base.top, base.right, bottom);
                } else {
                    view.setPadding(0, 0, 0, 0);
                }

                // Android 11+ 在 onPrepare 之后、onStart 之前先以目标 insets 调用这里，
                // 因此动画准备期间也要同步更新目标高度 state[2]，但不覆盖当前进度 state[1]。
                state[2] = ime.bottom;
                if (!managed) {
                    hasSentSettle[0] = false;
                }
                if (state[0] == 0) {
                    state[1] = ime.bottom;
                    if (managed) {
                        double imeCss = ime.bottom / effectiveDensity;
                        if (!hasSentSettle[0]
                            || lastEpoch[0] != epoch
                            || Math.abs(imeCss - lastSettle[0]) >= 0.5
                            || Math.abs(safeBottomCss - lastSettle[1]) >= 0.5) {
                            lastSettle[0] = imeCss;
                            lastSettle[1] = safeBottomCss;
                            lastEpoch[0] = epoch;
                            hasSentSettle[0] = true;
                            bridge.onKeyboard("settle", imeCss, imeCss, safeBottomCss);
                        }
                    }
                }
                if (managed || applyBaseInsets) return consumeIme(insets);
                return insets;
            });

            shell.setWindowInsetsAnimationCallback(new android.view.WindowInsetsAnimation.Callback(
                android.view.WindowInsetsAnimation.Callback.DISPATCH_MODE_STOP) {
                @Override public void onPrepare(android.view.WindowInsetsAnimation animation) {
                    if ((animation.getTypeMask() & WindowInsets.Type.ime()) != 0) {
                        state[0] = 1;
                    }
                }

                @Override public android.view.WindowInsetsAnimation.Bounds onStart(
                    android.view.WindowInsetsAnimation animation,
                    android.view.WindowInsetsAnimation.Bounds bounds) {
                    if ((animation.getTypeMask() & WindowInsets.Type.ime()) != 0) {
                        WindowInsets root = shell.getRootWindowInsets();
                        int targetIme = state[2];
                        if (targetIme == state[1] && root != null) {
                            targetIme = root.isVisible(WindowInsets.Type.ime())
                                ? root.getInsets(WindowInsets.Type.ime()).bottom : 0;
                        }
                        state[0] = 1;
                        state[2] = targetIme;
                        if (bridge.isManaged()) {
                            int bottomInset = root != null
                                ? root.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout()).bottom
                                : basePadding.bottom;
                            double effectiveDensity = density * safeZoomScale(bridge.zoomScale());
                            double safeBottomCss = applyBaseInsets ? 0 : (bottomInset / effectiveDensity);
                            bridge.onKeyboard("start", state[1] / effectiveDensity, targetIme / effectiveDensity, safeBottomCss);
                        }
                    }
                    return bounds;
                }

                @Override public WindowInsets onProgress(
                    WindowInsets insets,
                    List<android.view.WindowInsetsAnimation> runningAnimations) {
                    boolean hasIme = false;
                    for (int i = 0; i < runningAnimations.size(); i++) {
                        if ((runningAnimations.get(i).getTypeMask() & WindowInsets.Type.ime()) != 0) {
                            hasIme = true;
                            break;
                        }
                    }
                    if (!hasIme) return insets;
                    android.graphics.Insets base = insets.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
                    int currentIme = insets.getInsets(WindowInsets.Type.ime()).bottom;
                    basePadding.set(base.left, base.top, base.right, base.bottom);
                    state[1] = currentIme;
                    boolean managed = bridge.isManaged();
                    if (managed) {
                        if (applyBaseInsets) shell.setPadding(base.left, base.top, base.right, base.bottom);
                        double effectiveDensity = density * safeZoomScale(bridge.zoomScale());
                        double safeBottomCss = applyBaseInsets ? 0 : (base.bottom / effectiveDensity);
                        bridge.onKeyboard("progress", currentIme / effectiveDensity, state[2] / effectiveDensity, safeBottomCss);
                        return consumeIme(insets);
                    }
                    if (applyBaseInsets) {
                        shell.setPadding(base.left, base.top, base.right, Math.max(base.bottom, currentIme));
                        return consumeIme(insets);
                    }
                    return insets;
                }

                @Override public void onEnd(android.view.WindowInsetsAnimation animation) {
                    if ((animation.getTypeMask() & WindowInsets.Type.ime()) != 0) {
                        state[0] = 0;
                        WindowInsets root = shell.getRootWindowInsets();
                        int finalIme = root != null ? root.getInsets(WindowInsets.Type.ime()).bottom : state[2];
                        int bottomInset = root != null
                            ? root.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout()).bottom
                            : basePadding.bottom;
                        state[1] = finalIme;
                        state[2] = finalIme;
                        boolean managed = bridge.isManaged();
                        if (managed) {
                            if (applyBaseInsets) shell.setPadding(basePadding.left, basePadding.top, basePadding.right, basePadding.bottom);
                            double effectiveDensity = density * safeZoomScale(bridge.zoomScale());
                            double safeBottomCss = applyBaseInsets ? 0 : (bottomInset / effectiveDensity);
                            double finalImeCss = finalIme / effectiveDensity;
                            lastSettle[0] = finalImeCss;
                            lastSettle[1] = safeBottomCss;
                            lastEpoch[0] = bridge.managedEpoch();
                            hasSentSettle[0] = true;
                            bridge.onKeyboard("end", finalImeCss, finalImeCss, safeBottomCss);
                        } else {
                            hasSentSettle[0] = false;
                            if (applyBaseInsets) {
                                shell.setPadding(basePadding.left, basePadding.top, basePadding.right, Math.max(basePadding.bottom, finalIme));
                            }
                        }
                    }
                }
            });
            shell.requestApplyInsets();
        }

        private static double safeZoomScale(double raw) {
            return Double.isFinite(raw) && raw >= 0.1 ? raw : 1.0;
        }

        private static WindowInsets consumeIme(WindowInsets insets) {
            return new WindowInsets.Builder(insets)
                .setInsets(WindowInsets.Type.ime(), android.graphics.Insets.NONE)
                .setVisible(WindowInsets.Type.ime(), false)
                .build();
        }
    }
}

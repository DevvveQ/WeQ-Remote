package io.github.weqdevs.remote;

import android.app.Activity;
import android.content.Intent;
import android.content.res.Configuration;
import android.graphics.Color;
import android.graphics.drawable.GradientDrawable;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.view.View;
import android.view.WindowInsets;
import android.view.inputmethod.InputMethodManager;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.TextView;
import java.net.URI;
import java.util.Objects;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import org.json.JSONObject;
import androidnet.Androidnet;
import androidnet.Client;
import androidnet.Network;
import androidnet.StatusWait;
import androidnet.WebGateway;

public final class MainActivity extends Activity {
    private static final String AUTHORIZATION_REJECTED = "设备未授权或授权已被撤销，请重新配对";
    private enum FailureKind {
        PAIRING("配对未完成"), CONNECTION("暂时连不上电脑"), VERIFICATION("无法验证电脑连接"),
        AUTHORIZATION("电脑未授权这台手机"), WEB_LOAD("WeQ 页面加载失败"),
        WEB_STARTUP("WeQ 界面启动失败"), WEB_TIMEOUT("WeQ 页面加载超时");

        final String title;
        FailureKind(String title) { this.title = title; }
        boolean retriesWeb() { return this == WEB_LOAD || this == WEB_STARTUP || this == WEB_TIMEOUT; }
    }

    private static final class HomeFailure {
        final FailureKind kind;
        final String detail;
        HomeFailure(FailureKind kind, String detail) { this.kind = kind; this.detail = detail; }
    }

    private static final class RouteProbeEntry {
        final boolean ok;
        final long latencyMs;
        final Long connectMs;
        final String error;
        RouteProbeEntry(boolean ok, long latencyMs, Long connectMs, String error) {
            this.ok = ok; this.latencyMs = latencyMs; this.connectMs = connectMs; this.error = error;
        }
    }

    final Handler main = new Handler(Looper.getMainLooper());
    final ExecutorService worker = Executors.newSingleThreadExecutor();
    final ExecutorService cacheWorker = Executors.newSingleThreadExecutor();
    private final ExecutorService closer = Executors.newSingleThreadExecutor();
    private final ExecutorService pathWorker = Executors.newSingleThreadExecutor();
    private final ExecutorService probeWorker = Executors.newSingleThreadExecutor();
    private final ExecutorService discoveryWorker = Executors.newSingleThreadExecutor();
    private final ExecutorService routeSyncWorker = Executors.newSingleThreadExecutor();
    private final Network tailscale = Androidnet.newNetwork();
    private Client node;
    private StatusWait awaitingNetwork;
    private volatile int generation;
    private volatile Future<?> closing;
    private boolean enabled, online, busy, paired;
    private volatile boolean visible;
    private volatile boolean pairingInProgress;
    private boolean approvalInFlight;
    private String loginURL, endpoint, activeEndpoint, preferredEndpoint, token, claimID;
    private String fingerprint;
    private String connectionRoutes;
    private String routeSwitchError;
    private String routeRefreshNotice;
    private boolean routeRefreshNoticeWarning;
    private boolean switchingRoute, probingRoutes, decodingPhoto, lanDiscovering;
    private int photoDecodeGeneration, probeGeneration;
    private volatile LanDiscovery.CancelToken routeDiscoveryCancel = new LanDiscovery.CancelToken();
    private volatile LanDiscovery.CancelToken probeDiscoveryCancel = new LanDiscovery.CancelToken();
    private final java.util.Map<String, RouteProbeEntry> routeProbes = new java.util.HashMap<>();
    private final java.util.Set<String> probingEndpoints = new java.util.HashSet<>();
    private Runnable refreshRoutesDialog;
    private boolean allowsEmbedded;
    private boolean restoring;
    private boolean updatingConnection;
    private boolean computerVerified;
    private Runnable enrollmentAction;
    private boolean rememberedComputer, hasCachedWeb;
    private boolean addingComputer, credentialsReadable = true;
    private ConnectionStore.Catalog savedComputers = new ConnectionStore.Catalog();
    private static final int SCAN_PAIR = 7, SCAN_UPDATE = 8, PICK_QR_PAIR = 9, PICK_QR_UPDATE = 10;
    private long expiresAt;
    private String testControl;
    private volatile String networkDirectory;
    private String pendingNetworkDirectory;
    private Invitation enrolling;
    private long enrollmentDeadline;
    private View setupView;
    private android.widget.FrameLayout surface;
    private View webShell, webViewNotice, setupMenu, fallbackMenu;
    private boolean webMenuReady, insetWebView, webKeyboardManaged, webViewNoticeDismissed;
    private int webKeyboardEpoch;
    private static final long LOADING_OVERLAY_DELAY_MS = 250L;
    private boolean fallbackMenuDelayed;
    private boolean setupOverlayDelayed;
    private final Runnable revealFallbackMenu = () -> {
        fallbackMenuDelayed = false;
        if (fallbackMenu != null) renderConnectionMenu();
    };
    private final Runnable restoreLoadingOverlay = () -> {
        setupOverlayDelayed = false;
        if (this.webView != null && !this.webLoaded && !hasWebFailure() && !isDestroyed() && !isFinishing()) {
            showSetup();
            applyWebThemeAppearance();
            render();
        }
    };
    private boolean setupProgressFramePending;
    private String cachedBootstrapScript;
    android.webkit.WebView webView;
    private WebFeatures webFeatures;
    private LocalCacheSettings localCacheSettings;
    TextView networkState, computerState, detail, error, codeView, statusPill;
    private TextView scanLabel, albumLabel;
    private volatile HomeFailure failure;
    private String appVersion = "";
    private ConnectionHealth health = new ConnectionHealth();
    private String connectionRoute = "未选择";
    private android.net.ConnectivityManager connectivity;
    private android.net.ConnectivityManager.NetworkCallback pathMonitor;
    private volatile int healthEpoch;
    private int connectionRecovery, foregroundRevision;
    private boolean foregroundPending;
    private boolean eventCheckPending;
    private long lastEventCheck = -5000;
    private final Runnable eventCheck = new Runnable() { public void run() {
        if (!visible || !webLoaded || reconnectPaused) { eventCheckPending = false; return; }
        if (busy) { main.postDelayed(this, 250); return; }
        eventCheckPending = false;
        lastEventCheck = SystemClock.elapsedRealtime();
        verify();
    }};
    private final Runnable healthDeadline = () -> {
        if (!visible || !this.webLoaded) return;
        health.evaluate(SystemClock.elapsedRealtime());
        publishConnectionHealth();
        scheduleConnectionWarning();
    };
    private boolean checkingUpdates;
    EditText invitation;
    Button pairButton, verifyButton, retryButton;
    private Button cachedWebButton, cancelAddButton, loginTailscaleButton, useAutoRouteButton, openRoutesButton;
    android.view.View scanButton, albumButton;
    private LinearLayout pairSection;
    private android.widget.ProgressBar progress;
    private android.widget.ProgressBar developmentRing;
    private TextView developmentCount;
    private DownloadRing downloadRing;
    private WebDownloadProgress webDownload;
    private WebDownloadProgress.Development webDevelopmentProgress;
    private int webStartupRevision;
    private android.widget.ImageView markIcon;
    private android.view.View statusDot;
    private int accentColor, idleDotColor;
    private boolean syncComputerThemeAccent;
    private String localThemeAccent, computerThemeAccent;
    private volatile String webThemeAccent = "";
    private volatile int pageZoomPercent = PageZoom.DEFAULT_PERCENT;
    private View zoomOverlay;
    private int zoomDraftPercent = PageZoom.DEFAULT_PERCENT;
    private boolean zoomHasUncommitted;
    private long lastZoomApplyAt;
    private Runnable pendingZoomApply;
    private volatile int lastWebWidthPx;
    private volatile float displayDensity = 1f;
    private String webThemeMode;
    private Runnable repaintHomeTheme, repaintThemeSettings;
    private boolean webLoaded;
    private boolean reloadingWebRelease;
    private String webStartupURL;
    private volatile WebGateway webGateway;
    private String webLoadingStage = "正在准备网页连接";
    private String webStartupProblem;
    private final Runnable webStartupTimeout = () -> {
        if (webLoaded || webGateway == null) return;
        String detail = "最后进度：" + webLoadingStage + "。" + (webStartupProblem == null ? webRecovery() : webStartupProblem);
        if (webView == null) finishWebFailure(FailureKind.WEB_TIMEOUT, detail);
        else failWebLoad(FailureKind.WEB_TIMEOUT, detail);
    };
    private boolean reconnectPaused;
    private final Runnable approvalPoll = new Runnable() { public void run() { pollApproval(); } };
    private final Runnable reconnectPoll = () -> {
        if (!visible || busy || reconnectPaused) return;
        if (node != null && paired) verify();
        else if (claimID == null) restoreComputer();
    };

    private android.net.Network defaultNetwork;
    private android.net.LinkProperties defaultLink;
    private volatile long pathRevision;

    private void startPathMonitor() {
        connectivity = (android.net.ConnectivityManager) getSystemService(CONNECTIVITY_SERVICE);
        if (connectivity == null || pathMonitor != null) return;
        pathMonitor = new android.net.ConnectivityManager.NetworkCallback() {
            @Override public void onCapabilitiesChanged(android.net.Network network, android.net.NetworkCapabilities capabilities) {
                main.post(() -> publishNetworkCost());
            }
            @Override public void onLinkPropertiesChanged(android.net.Network network, android.net.LinkProperties properties) {
                main.post(() -> { if (pathMonitor == this) pathChanged(network, properties); });
            }
            @Override public void onLost(android.net.Network network) {
                main.post(() -> { if (pathMonitor == this && network.equals(defaultNetwork)) pathChanged(null, null); });
            }
        };
        connectivity.registerDefaultNetworkCallback(pathMonitor);
        android.content.IntentFilter filter = new android.content.IntentFilter(android.net.ConnectivityManager.ACTION_RESTRICT_BACKGROUND_CHANGED);
        if (android.os.Build.VERSION.SDK_INT >= 33) registerReceiver(dataSaverReceiver, filter, android.content.Context.RECEIVER_NOT_EXPORTED);
        else registerReceiver(dataSaverReceiver, filter);
        android.net.Network active = connectivity.getActiveNetwork();
        pathChanged(active, active == null ? null : connectivity.getLinkProperties(active));
    }

    private void pathChanged(android.net.Network network, android.net.LinkProperties properties) {
        publishNetworkCost();
        if (!visible || pathMonitor == null) return;
        boolean available = network != null;
        boolean changed = health.networkAvailable != available || !Objects.equals(defaultNetwork, network) || !Objects.equals(defaultLink, properties);
        defaultNetwork = network;
        defaultLink = properties;
        health.networkChanged(available, SystemClock.elapsedRealtime());
        publishConnectionHealth();
        scheduleConnectionWarning();
        if (!changed) return;
        long revision = ++pathRevision;
        pathWorker.execute(() -> {
            if (revision != pathRevision) return;
            try {
                String name = properties == null || properties.getInterfaceName() == null ? "" : properties.getInterfaceName();
                String gateway = "";
                if (properties != null) {
                    for (android.net.RouteInfo route : properties.getRoutes()) {
                        if (!route.isDefaultRoute() || route.getGateway() == null || route.getGateway().isAnyLocalAddress()) continue;
                        gateway = route.getGateway().getHostAddress().split("%")[0];
                        if (route.getGateway() instanceof java.net.Inet4Address) break;
                    }
                }
                Androidnet.updateNetwork(interfaceSnapshot(), name, gateway);
            } catch (Exception ignored) {
                // 路径读取失败时仍验证电脑连接。
            }
            main.post(() -> { if (revision == pathRevision) requestConnectionCheck(true); });
        });
    }

    private final android.content.BroadcastReceiver dataSaverReceiver = new android.content.BroadcastReceiver() {
        @Override public void onReceive(android.content.Context context, android.content.Intent intent) { publishNetworkCost(); }
    };
    private NetworkCost networkCost() {
        android.net.ConnectivityManager manager = (android.net.ConnectivityManager) getSystemService(CONNECTIVITY_SERVICE);
        if (manager == null || manager.getActiveNetwork() == null) return new NetworkCost(false, false, false);
        boolean metered = manager.isActiveNetworkMetered();
        boolean constrained = metered && manager.getRestrictBackgroundStatus() != android.net.ConnectivityManager.RESTRICT_BACKGROUND_STATUS_DISABLED;
        return new NetworkCost(true, constrained, metered);
    }
    String networkCostJSON() {
        NetworkCost cost = networkCost();
        try { return new org.json.JSONObject().put("state", cost.state()).put("constrained", cost.constrained).put("metered", cost.metered).put("source", "android").toString(); }
        catch (org.json.JSONException impossible) { throw new IllegalStateException(impossible); }
    }
    private void publishNetworkCost() {
        if (webFeatures != null) webFeatures.networkCost(networkCostJSON());
    }
    private volatile String dataSaverMode = "auto";
    void setNetworkPreference(String mode) {
        if (mode.equals("auto") || mode.equals("always") || mode.equals("never")) dataSaverMode = mode;
    }
    private boolean dataSaverEnabled() {
        return networkCost().reduce(dataSaverMode);
    }

    private void requestConnectionCheck(boolean immediately) {
        if (!visible || !webLoaded || reconnectPaused || eventCheckPending) return;
        eventCheckPending = true;
        main.postDelayed(eventCheck, immediately ? 0 : Math.max(0, lastEventCheck + 5000 - SystemClock.elapsedRealtime()));
    }

    private void scheduleConnectionWarning() {
        main.removeCallbacks(healthDeadline);
        if (!visible || !webLoaded) return;
        Long deadline = health.nextDeadline();
        if (deadline != null) main.postDelayed(healthDeadline, Math.max(0, deadline - SystemClock.elapsedRealtime()));
    }

    private void publishConnectionHealth() {
        if (webLoaded && webFeatures != null) webFeatures.connectionState(health.state(), connectionRecovery, foregroundRevision, preferredEndpoint != null);
    }

    void receiveConnectionFailure(android.webkit.WebView page) {
        if (webView != page || !webLoaded || !visible || reconnectPaused) return;
        health.failed(SystemClock.elapsedRealtime());
        scheduleConnectionWarning();
        requestConnectionCheck(false);
    }

    @Override public void onCreate(Bundle saved) {
        super.onCreate(saved);
        go.Seq.setContext(getApplicationContext());
        try {
            android.content.pm.PackageInfo info = getPackageManager().getPackageInfo(getPackageName(), 0);
            String build = Long.toString(android.os.Build.VERSION.SDK_INT >= 28 ? info.getLongVersionCode() : info.versionCode);
            Androidnet.setDeviceInfo(new JSONObject().put("platform", "android")
                .put("model", android.os.Build.MANUFACTURER + " " + android.os.Build.MODEL)
                .put("osVersion", android.os.Build.VERSION.RELEASE)
                .put("appVersion", info.versionName).put("appBuild", build).toString());
        } catch (Exception ignored) { }
        try {
            Androidnet.setWebStorageDirectory(new java.io.File(getNoBackupFilesDir(), "web-origins").getAbsolutePath());
            Androidnet.setWebCacheDirectory(webCodeDirectory());
        }
        catch (Exception ignored) { }
        if (BuildConfig.TESTING && getIntent().getBooleanExtra("isolated_ts_test", false)) {
            String control = getIntent().getStringExtra("test_control");
            try {
                URI uri = new URI(control);
                if ("http".equals(uri.getScheme()) && "127.0.0.1".equals(uri.getHost()) && uri.getPort() > 0 && uri.getUserInfo() == null && "".equals(uri.getPath()) && uri.getQuery() == null && uri.getFragment() == null) testControl = control;
            } catch (Exception ignored) { }
        }
        try { savedComputers = ConnectionStore.load(this, getPreferences(MODE_PRIVATE).getString("networkState", "")); }
        catch (Exception ignored) { credentialsReadable = false; }
        rememberedComputer = savedComputers.current() != null;
        useSavedNetwork();
        updateCachedWebAvailability();
        reconnectPaused = !getPreferences(MODE_PRIVATE).getBoolean("autoConnectOnLaunch", true);
        syncComputerThemeAccent = getPreferences(MODE_PRIVATE).getBoolean("syncComputerThemeAccent", true);
        localThemeAccent = ThemeAccent.preset(getPreferences(MODE_PRIVATE).getString("localThemeAccent", null));
        webThemeAccent = syncComputerThemeAccent ? "" : localThemeAccent;
        pageZoomPercent = PageZoom.clamp(getPreferences(MODE_PRIVATE).getInt("pageZoomPercent", PageZoom.DEFAULT_PERCENT));
        displayDensity = Math.max(0.1f, getResources().getDisplayMetrics().density);
        lastWebWidthPx = getResources().getDisplayMetrics().widthPixels;
        buildUI();
        // 网页与连接页都铺满整屏；系统栏透明，连接页自己按 insets 留白。
        if (android.os.Build.VERSION.SDK_INT >= 30) {
            getWindow().setDecorFitsSystemWindows(false);
            getWindow().setStatusBarColor(Color.TRANSPARENT);
            getWindow().setNavigationBarColor(Color.TRANSPARENT);
            boolean dark = (getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES;
            android.view.WindowInsetsController controller = getWindow().getDecorView().getWindowInsetsController();
            if (controller != null) {
                int mask = android.view.WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS | android.view.WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS;
                controller.setSystemBarsAppearance(dark ? 0 : mask, mask);
            }
        }
        invitation.setSaveEnabled(false);
        if (getIntent().getData() != null) invitation.setText(getIntent().getData().toString());
        if (testControl != null) { invitation.setText(getIntent().getStringExtra("test_invitation")); enabled = true; }
        insetWebView = android.os.Build.VERSION.SDK_INT >= 30 && !webViewHandlesSafeArea();
        mountSurface();
        showSetup();
        renderConnectionMenu();
    }

    @Override protected void onResume() {
        super.onResume(); visible = true;
        healthEpoch++;
        ensureCredentialsLoaded(false);
        health.resume(SystemClock.elapsedRealtime());
        startPathMonitor();
        scheduleConnectionWarning();
        if (webView != null) {
            webView.onResume();
            if (!reconnectPaused && !hasWebFailure()) {
                if (node != null && paired) verify(); else restoreComputer();
            }
            return;
        }
        if (pairingInProgress) {
            if (claimID != null) pollApproval();
            else if (paired) finishPairing();
            else if (enrolling != null && node != null) refreshNetwork();
            return;
        }
        if (!BuildConfig.TESTING && invitation.length() > 0) { main.post(this::pair); return; }
        if (node == null && !busy && !restoreComputer() && enabled) startNetwork();
    }
    @Override protected void onStop() {
        visible = false;
        healthEpoch++;
        cancelRouteDiscovery();
        cancelProbeDiscovery();
        if (webLoaded && !reconnectPaused) foregroundPending = true;
        main.removeCallbacks(eventCheck); eventCheckPending = false;
        health.suspend();
        main.removeCallbacks(healthDeadline);
        if (connectivity != null && pathMonitor != null) { connectivity.unregisterNetworkCallback(pathMonitor); unregisterReceiver(dataSaverReceiver); }
        pathMonitor = null;
        defaultNetwork = null; defaultLink = null; pathRevision++;
        main.removeCallbacks(reconnectPoll);
        main.removeCallbacks(approvalPoll);
        if (webView == null && !pairingInProgress) {
            HomeFailure previousFailure = failure;
            stopNetwork(false);
            if (previousFailure != null && (previousFailure.kind.retriesWeb() || previousFailure.kind == FailureKind.AUTHORIZATION)) {
                failure = previousFailure;
                render();
            }
        }
        super.onStop();
    }
    @Override protected void onPause() {
        if (webView != null) webView.onPause();
        super.onPause();
    }
    @Override public void onConfigurationChanged(Configuration configuration) {
        super.onConfigurationChanged(configuration);
        displayDensity = Math.max(0.1f, getResources().getDisplayMetrics().density);
        if (webView == null) lastWebWidthPx = getResources().getDisplayMetrics().widthPixels;
        // 旋转只重排当前界面，保留 WebView、原生选择器回调和在途下载。
        if (webThemeMode == null) applyWebThemeAppearance();
        getWindow().getDecorView().requestApplyInsets();
        if (webView != null) webView.requestApplyInsets();
        if (setupView != null) setupView.requestApplyInsets();
        if (zoomOverlay != null && zoomOverlay.getLayoutParams() instanceof android.widget.FrameLayout.LayoutParams) {
            android.widget.FrameLayout.LayoutParams lp = (android.widget.FrameLayout.LayoutParams) zoomOverlay.getLayoutParams();
            int nextWidth = Math.min(Math.max(dp(260), getResources().getDisplayMetrics().widthPixels - dp(32)), dp(420));
            if (lp.width != nextWidth) {
                lp.width = nextWidth;
                zoomOverlay.setLayoutParams(lp);
            }
            zoomOverlay.requestApplyInsets();
        }
    }
    @Override protected void onDestroy() {
        stopNetwork(true);
        closer.submit(tailscale::destroy);
        main.removeCallbacksAndMessages(null);
        worker.shutdownNow(); cacheWorker.shutdownNow(); pathWorker.shutdownNow(); probeWorker.shutdownNow(); discoveryWorker.shutdownNow(); routeSyncWorker.shutdownNow(); closer.shutdown();
        super.onDestroy();
    }
    @Override protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        if (intent.getData() != null) { invitation.setText(intent.getData().toString()); main.post(this::pair); }
    }

    private void buildUI() {
        boolean dark = (getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES;
        final int pageColor = dark ? Color.rgb(18, 20, 22) : Color.rgb(245, 247, 247);
        final int card = dark ? Color.rgb(30, 34, 35) : Color.WHITE;
        final int border = dark ? Color.rgb(59, 67, 68) : Color.rgb(212, 220, 220);
        final int muted = dark ? Color.rgb(170, 179, 180) : Color.rgb(98, 110, 112);
        final int ink = dark ? Color.rgb(236, 240, 240) : Color.rgb(24, 30, 31);
        final int errorColor = dark ? Color.rgb(255, 160, 150) : Color.rgb(170, 35, 30);
        final int pad = dp(24);
        idleDotColor = dark ? Color.rgb(140, 148, 149) : Color.rgb(176, 183, 184);

        // 全屏三段式首页：顶部状态条、居中状态区、贴近拇指的底部操作坞。
        android.widget.FrameLayout page = new android.widget.FrameLayout(this);
        page.setBackgroundColor(pageColor);
        setupView = page;
        class HomeColumn extends LinearLayout {
            int safeHeight;
            HomeColumn() { super(MainActivity.this); }
            @Override protected void onMeasure(int widthSpec, int heightSpec) {
                safeHeight = Math.max(0, View.MeasureSpec.getSize(heightSpec) - getPaddingTop() - getPaddingBottom());
                super.onMeasure(widthSpec, heightSpec);
            }
        }
        HomeColumn column = new HomeColumn();
        column.setOrientation(LinearLayout.VERTICAL);
        column.setPadding(pad, dp(8), pad, dp(10));
        page.addView(column, new android.widget.FrameLayout.LayoutParams(Math.min(getResources().getDisplayMetrics().widthPixels, dp(496)), -1, android.view.Gravity.TOP | android.view.Gravity.CENTER_HORIZONTAL));
        page.setOnApplyWindowInsetsListener((view, insets) -> {
            android.graphics.Rect bars = WindowInsetsHelper.contentInsets(insets);
            column.setPadding(bars.left + pad, bars.top + dp(8), bars.right + pad, bars.bottom + dp(10));
            return insets;
        });
        page.requestApplyInsets();

        LinearLayout topBar = new LinearLayout(this);
        topBar.setOrientation(LinearLayout.HORIZONTAL);
        topBar.setGravity(android.view.Gravity.CENTER_VERTICAL);
        android.widget.ImageView brandMark = new android.widget.ImageView(this);
        brandMark.setImageResource(getResources().getIdentifier("ic_computer", "drawable", getPackageName()));
        brandMark.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        android.widget.ImageView dropdown = new android.widget.ImageView(this);
        dropdown.setImageResource(getResources().getIdentifier("ic_chevron_down", "drawable", getPackageName()));
        dropdown.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        LinearLayout computerMark = new LinearLayout(this);
        computerMark.setGravity(android.view.Gravity.CENTER);
        computerMark.addView(brandMark, new LinearLayout.LayoutParams(dp(18), dp(18)));
        LinearLayout.LayoutParams dropdownParams = new LinearLayout.LayoutParams(dp(12), dp(12));
        dropdownParams.setMarginStart(dp(3));
        computerMark.addView(dropdown, dropdownParams);
        android.widget.FrameLayout computerMenu = new android.widget.FrameLayout(this);
        computerMenu.setContentDescription("切换电脑");
        computerMenu.setTooltipText("切换电脑");
        computerMenu.setFocusable(true);
        computerMenu.setOnClickListener(view -> showComputerMenu(view, errorColor));
        computerMenu.addView(computerMark, new android.widget.FrameLayout.LayoutParams(dp(44), dp(30), android.view.Gravity.CENTER));
        topBar.addView(computerMenu, new LinearLayout.LayoutParams(dp(44), dp(44)));
        TextView brand = text("WeQ Remote", 16);
        brand.setTypeface(null, android.graphics.Typeface.BOLD);
        brand.setTextColor(ink);
        brand.setPadding(dp(10), 0, 0, 0);
        brand.setSingleLine(true);
        brand.setAutoSizeTextTypeUniformWithConfiguration(12, 16, 1, android.util.TypedValue.COMPLEX_UNIT_SP);
        topBar.addView(brand, new LinearLayout.LayoutParams(0, -2, 1f));
        LinearLayout statusChip = new LinearLayout(this);
        statusChip.setOrientation(LinearLayout.HORIZONTAL);
        statusChip.setGravity(android.view.Gravity.CENTER_VERTICAL);
        statusChip.setPadding(dp(12), dp(6), dp(12), dp(6));
        statusChip.setBackground(background(card, border, dp(100)));
        statusDot = new android.view.View(this);
        statusDot.setBackground(oval(idleDotColor));
        statusChip.addView(statusDot, new LinearLayout.LayoutParams(dp(6), dp(6)));
        statusPill = text("未配对", 12);
        statusPill.setTextColor(muted);
        statusPill.setPadding(dp(6), 0, 0, 0);
        statusChip.addView(statusPill);
        topBar.addView(statusChip);
        setupMenu = connectionMenuButton("更多", ink);
        topBar.addView(setupMenu, new LinearLayout.LayoutParams(dp(44), dp(44)));
        column.addView(topBar);

        final int markHeight = dp(150);
        LinearLayout.LayoutParams markParams = new LinearLayout.LayoutParams(-1, markHeight);
        LinearLayout heroColumn = new LinearLayout(this);
        heroColumn.setOrientation(LinearLayout.VERTICAL);
        heroColumn.setGravity(android.view.Gravity.CENTER_HORIZONTAL);
        android.widget.ScrollView scroll = new android.widget.ScrollView(this) {
            @Override protected void onMeasure(int widthSpec, int heightSpec) {
                super.onMeasure(widthSpec, heightSpec);
                // 优先固定圆心；内容放不下时先让顶部留白让位。
                int preferredInset = Math.round(column.safeHeight * 0.36f) - topBar.getMeasuredHeight() - markHeight / 2;
                int contentHeight = heroColumn.getMeasuredHeight() - markParams.topMargin;
                int inset = Math.max(0, Math.min(preferredInset, getMeasuredHeight() - contentHeight));
                if (inset != markParams.topMargin) {
                    markParams.topMargin = inset;
                    heroColumn.forceLayout();
                    super.onMeasure(widthSpec, heightSpec);
                }
            }
        };
        scroll.setOverScrollMode(View.OVER_SCROLL_IF_CONTENT_SCROLLS);
        column.addView(scroll, new LinearLayout.LayoutParams(-1, 0, 1f));
        scroll.addView(heroColumn, new android.widget.ScrollView.LayoutParams(-1, -2));
        android.widget.FrameLayout markFrame = new android.widget.FrameLayout(this);
        heroColumn.addView(markFrame, markParams);
        android.view.View disc = new android.view.View(this);
        disc.setBackground(oval(Color.TRANSPARENT));
        markFrame.addView(disc, new android.widget.FrameLayout.LayoutParams(dp(108), dp(108), android.view.Gravity.CENTER));
        downloadRing = new DownloadRing(this);
        markFrame.addView(downloadRing, new android.widget.FrameLayout.LayoutParams(dp(142), dp(142), android.view.Gravity.CENTER));
        markIcon = new android.widget.ImageView(this);
        markIcon.setImageResource(getResources().getIdentifier("ic_computer", "drawable", getPackageName()));
        markIcon.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        markFrame.addView(markIcon, new android.widget.FrameLayout.LayoutParams(dp(44), dp(44), android.view.Gravity.CENTER));
        progress = new android.widget.ProgressBar(this);
        progress.setIndeterminate(true);
        progress.setVisibility(View.GONE);
        markFrame.addView(progress, new android.widget.FrameLayout.LayoutParams(dp(44), dp(44), android.view.Gravity.CENTER));
        developmentRing = new android.widget.ProgressBar(this);
        developmentRing.setIndeterminate(true);
        developmentRing.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        developmentRing.setVisibility(View.GONE);
        markFrame.addView(developmentRing, new android.widget.FrameLayout.LayoutParams(dp(138), dp(138), android.view.Gravity.CENTER));
        developmentCount = text("", 18);
        developmentCount.setGravity(android.view.Gravity.CENTER);
        developmentCount.setMaxLines(2);
        developmentCount.setAutoSizeTextTypeUniformWithConfiguration(11, 18, 1, android.util.TypedValue.COMPLEX_UNIT_SP);
        developmentCount.setVisibility(View.GONE);
        markFrame.addView(developmentCount, new android.widget.FrameLayout.LayoutParams(dp(104), dp(60), android.view.Gravity.CENTER));
        computerState = text("连接电脑", 22);
        computerState.setTypeface(null, android.graphics.Typeface.BOLD);
        computerState.setTextColor(ink);
        computerState.setGravity(android.view.Gravity.CENTER);
        LinearLayout.LayoutParams titleParams = new LinearLayout.LayoutParams(-1, -2);
        titleParams.topMargin = dp(18);
        heroColumn.addView(computerState, titleParams);
        detail = text("", 14);
        detail.setTextColor(muted);
        detail.setGravity(android.view.Gravity.CENTER);
        LinearLayout.LayoutParams detailParams = new LinearLayout.LayoutParams(-1, -2);
        detailParams.topMargin = dp(8);
        heroColumn.addView(detail, detailParams);
        codeView = text("", 34);
        codeView.setTypeface(android.graphics.Typeface.MONOSPACE);
        codeView.setTextColor(ink);
        codeView.setGravity(android.view.Gravity.CENTER);
        codeView.setVisibility(View.GONE);
        LinearLayout.LayoutParams codeParams = new LinearLayout.LayoutParams(-2, -2);
        codeParams.topMargin = dp(14);
        heroColumn.addView(codeView, codeParams);
        error = text("", 13);
        error.setTextColor(errorColor);
        error.setGravity(android.view.Gravity.CENTER);
        LinearLayout.LayoutParams errorParams = new LinearLayout.LayoutParams(-1, -2);
        errorParams.topMargin = dp(10);
        heroColumn.addView(error, errorParams);
        verifyButton = button("验证连通", this::verify);
        verifyButton.setVisibility(View.GONE);
        LinearLayout.LayoutParams verifyParams = new LinearLayout.LayoutParams(-2, -2);
        verifyParams.topMargin = dp(12);
        heroColumn.addView(verifyButton, verifyParams);
        loginTailscaleButton = button("打开 Tailscale 登录", this::openTailscaleLogin);
        loginTailscaleButton.setVisibility(View.GONE);
        LinearLayout.LayoutParams loginParams = new LinearLayout.LayoutParams(-2, -2);
        loginParams.topMargin = dp(12);
        heroColumn.addView(loginTailscaleButton, loginParams);
        useAutoRouteButton = button("切回自动选路", () -> selectRoutePreference(null, false));
        useAutoRouteButton.setVisibility(View.GONE);
        LinearLayout.LayoutParams autoRouteParams = new LinearLayout.LayoutParams(-2, -2);
        autoRouteParams.topMargin = dp(8);
        heroColumn.addView(useAutoRouteButton, autoRouteParams);
        openRoutesButton = button("连接方式与地址", this::showRoutesDialog);
        openRoutesButton.setVisibility(View.GONE);
        LinearLayout.LayoutParams openRoutesParams = new LinearLayout.LayoutParams(-2, -2);
        openRoutesParams.topMargin = dp(8);
        heroColumn.addView(openRoutesButton, openRoutesParams);

        LinearLayout dock = new LinearLayout(this);
        dock.setOrientation(LinearLayout.VERTICAL);
        column.addView(dock, new LinearLayout.LayoutParams(-1, -2));

        pairSection = new LinearLayout(this);
        pairSection.setOrientation(LinearLayout.VERTICAL);
        dock.addView(pairSection, new LinearLayout.LayoutParams(-1, -2));
        LinearLayout scanRow = new LinearLayout(this);
        scanRow.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout scan = new LinearLayout(this);
        scan.setOrientation(LinearLayout.HORIZONTAL);
        scan.setGravity(android.view.Gravity.CENTER);
        scan.setContentDescription("扫码");
        scan.setFocusable(true);
        scan.setClickable(true);
        android.widget.ImageView scanIcon = new android.widget.ImageView(this);
        scanIcon.setImageResource(getResources().getIdentifier("ic_scan", "drawable", getPackageName()));
        scanIcon.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        scan.addView(scanIcon, new LinearLayout.LayoutParams(dp(22), dp(22)));
        scanLabel = text("扫码连接", 17);
        scanLabel.setTypeface(null, android.graphics.Typeface.BOLD);
        scanLabel.setPadding(dp(12), 0, 0, 0);
        scan.addView(scanLabel);
        scan.setOnClickListener(v -> scanConnection(SCAN_PAIR));
        scanButton = scan;
        scanRow.addView(scan, new LinearLayout.LayoutParams(0, dp(58), 1));

        LinearLayout album = new LinearLayout(this);
        album.setOrientation(LinearLayout.HORIZONTAL);
        album.setGravity(android.view.Gravity.CENTER);
        album.setPadding(dp(16), 0, dp(16), 0);
        album.setContentDescription("从相册选择二维码");
        album.setFocusable(true);
        album.setClickable(true);
        android.widget.ImageView albumIcon = new android.widget.ImageView(this);
        albumIcon.setImageResource(getResources().getIdentifier("ic_photo", "drawable", getPackageName()));
        albumIcon.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        album.addView(albumIcon, new LinearLayout.LayoutParams(dp(20), dp(20)));
        albumLabel = text("相册", 16);
        albumLabel.setTypeface(null, android.graphics.Typeface.BOLD);
        albumLabel.setPadding(dp(6), 0, 0, 0);
        album.addView(albumLabel);
        album.setOnClickListener(v -> pickQrFromAlbum(PICK_QR_PAIR));
        albumButton = album;
        LinearLayout.LayoutParams albumParams = new LinearLayout.LayoutParams(-2, dp(58));
        albumParams.leftMargin = dp(10);
        scanRow.addView(album, albumParams);
        pairSection.addView(scanRow, new LinearLayout.LayoutParams(-1, -2));
        LinearLayout input = new LinearLayout(this);
        input.setGravity(android.view.Gravity.CENTER_VERTICAL);
        input.setPadding(dp(14), dp(4), dp(6), dp(4));
        input.setBackground(background(card, border, dp(16)));
        LinearLayout.LayoutParams inputParams = new LinearLayout.LayoutParams(-1, -2);
        inputParams.topMargin = dp(12);
        pairSection.addView(input, inputParams);
        android.widget.ImageView linkIcon = new android.widget.ImageView(this);
        linkIcon.setImageResource(getResources().getIdentifier("ic_link", "drawable", getPackageName()));
        linkIcon.setColorFilter(muted);
        linkIcon.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        input.addView(linkIcon, new LinearLayout.LayoutParams(dp(16), dp(16)));
        invitation = new EditText(this);
        invitation.setHint("粘贴配对链接");
        invitation.setTextSize(15);
        invitation.setBackgroundColor(Color.TRANSPARENT);
        invitation.setSingleLine(true);
        invitation.setMinHeight(dp(48));
        invitation.setInputType(android.text.InputType.TYPE_CLASS_TEXT | android.text.InputType.TYPE_TEXT_VARIATION_URI | android.text.InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        invitation.setImeOptions(android.view.inputmethod.EditorInfo.IME_ACTION_GO);
        invitation.setOnEditorActionListener((view, action, event) -> { if (action == android.view.inputmethod.EditorInfo.IME_ACTION_GO) { pair(); return true; } return false; });
        invitation.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        invitation.setPadding(dp(8), 0, 0, 0);
        input.addView(invitation, new LinearLayout.LayoutParams(0, -2, 1));
        pairButton = new Button(this);
        pairButton.setText("");
        pairButton.setContentDescription("连接电脑");
        pairButton.setMinHeight(0);
        pairButton.setMinimumHeight(0);
        pairButton.setMinWidth(0);
        pairButton.setMinimumWidth(0);
        pairButton.setPadding(0, 0, 0, 0);
        android.graphics.drawable.Drawable playIcon = getDrawable(getResources().getIdentifier("ic_arrow_right", "drawable", getPackageName())).mutate();
        pairButton.setCompoundDrawablesWithIntrinsicBounds(playIcon, null, null, null);
        pairButton.setOnClickListener(view -> pair());
        input.addView(pairButton, new LinearLayout.LayoutParams(dp(48), dp(48)));

        retryButton = new Button(this);
        retryButton.setText("连接");
        retryButton.setAllCaps(false);
        retryButton.setTextSize(16);
        retryButton.setTypeface(null, android.graphics.Typeface.BOLD);
        retryButton.setGravity(android.view.Gravity.CENTER);
        retryButton.setVisibility(View.GONE);
        retryButton.setOnClickListener(view -> {
            if (isConnecting()) { reconnectPaused = true; disconnectNetwork(); }
            else if (canReloadFailedWeb()) reloadWebView();
            else retryComputer();
        });
        LinearLayout.LayoutParams retryParams = new LinearLayout.LayoutParams(-1, dp(52));
        retryParams.topMargin = dp(12);
        dock.addView(retryButton, retryParams);

        cachedWebButton = new Button(this);
        cachedWebButton.setText("直接进入本地缓存界面");
        cachedWebButton.setAllCaps(false);
        cachedWebButton.setMinHeight(dp(48));
        cachedWebButton.setBackground(new android.graphics.drawable.RippleDrawable(
            android.content.res.ColorStateList.valueOf(0x22000000), null, oval(Color.WHITE)));
        cachedWebButton.setOnClickListener(view -> openCachedWeb());
        dock.addView(cachedWebButton, new LinearLayout.LayoutParams(-1, -2));
        cancelAddButton = button("取消添加电脑", () -> {
            photoDecodeGeneration++;
            decodingPhoto = false;
            addingComputer = false;
            disconnectNetwork();
            useSavedNetwork();
        });
        cancelAddButton.setMinHeight(dp(48));
        cancelAddButton.setBackground(new android.graphics.drawable.RippleDrawable(
            android.content.res.ColorStateList.valueOf(0x22000000), null, oval(Color.WHITE)));
        cancelAddButton.setVisibility(View.GONE);
        dock.addView(cancelAddButton, new LinearLayout.LayoutParams(-1, -2));
        repaintHomeTheme = () -> {
            int fill = ThemeAccent.fill(themeAccent(), dark), actionText = ThemeAccent.onFill(fill);
            accentColor = ThemeAccent.readable(fill, dark);
            int tint = ThemeAccent.tint(accentColor, 30);
            android.content.res.ColorStateList accentTint = android.content.res.ColorStateList.valueOf(accentColor);
            android.content.res.ColorStateList ripple = android.content.res.ColorStateList.valueOf(ThemeAccent.tint(actionText, 48));
            brandMark.setColorFilter(accentColor);
            dropdown.setColorFilter(accentColor);
            computerMark.setBackground(background(tint, Color.TRANSPARENT, dp(9)));
            computerMenu.setForeground(new android.graphics.drawable.RippleDrawable(accentTint.withAlpha(40), null, oval(Color.WHITE)));
            ((android.widget.ImageButton) setupMenu).setColorFilter(accentColor);
            ((GradientDrawable) disc.getBackground()).setColor(ThemeAccent.tint(accentColor, 26));
            downloadRing.setAccent(accentColor);
            markIcon.setColorFilter(accentColor);
            progress.setIndeterminateTintList(accentTint);
            developmentRing.setIndeterminateTintList(accentTint);
            developmentCount.setTextColor(accentColor);
            scan.setBackground(new android.graphics.drawable.RippleDrawable(ripple, background(fill, fill, dp(16)), null));
            scanIcon.setColorFilter(actionText);
            scanLabel.setTextColor(actionText);
            album.setBackground(new android.graphics.drawable.RippleDrawable(android.content.res.ColorStateList.valueOf(0x22000000), background(card, border, dp(16)), null));
            albumIcon.setColorFilter(accentColor);
            albumLabel.setTextColor(accentColor);
            pairButton.setBackground(new android.graphics.drawable.RippleDrawable(ripple, oval(fill), null));
            playIcon.setTint(actionText);
            retryButton.setTextColor(accentColor);
            retryButton.setBackground(new android.graphics.drawable.RippleDrawable(android.content.res.ColorStateList.valueOf(0x22000000), background(tint, tint, dp(14)), null));
            cachedWebButton.setTextColor(accentColor);
            cancelAddButton.setTextColor(accentColor);
            loginTailscaleButton.setTextColor(accentColor);
            useAutoRouteButton.setTextColor(accentColor);
            openRoutesButton.setTextColor(accentColor);
            ((GradientDrawable) statusDot.getBackground()).setColor(statusText().equals("连接中") || claimID != null ? accentColor : idleDotColor);
        };
        repaintHomeTheme.run();

        // 网络状态留作连接模型，详情在菜单呈现，不堆在首页。
        networkState = text("Tailscale：未启动", 11);
        networkState.setTextColor(muted);
        networkState.setGravity(android.view.Gravity.CENTER);
        try { appVersion = getPackageManager().getPackageInfo(getPackageName(), 0).versionName; } catch (Exception ignored) { }
        invitation.addTextChangedListener(new android.text.TextWatcher() {
            public void beforeTextChanged(CharSequence value, int start, int count, int after) { }
            public void onTextChanged(CharSequence value, int start, int before, int count) { render(); }
            public void afterTextChanged(android.text.Editable value) { }
        });
        render();
    }
    private TextView text(String value, int size) { TextView view = new TextView(this); view.setText(value); view.setTextSize(size); view.setLineSpacing(dp(3), 1); return view; }
    private android.graphics.drawable.Drawable background(int fill, int border) { return background(fill, border, dp(8)); }
    private android.graphics.drawable.Drawable background(int fill, int border, int radius) {
        GradientDrawable shape = new GradientDrawable(); shape.setColor(fill); shape.setCornerRadius(radius); shape.setStroke(dp(1), border); return shape;
    }
    private GradientDrawable oval(int fill) {
        GradientDrawable shape = new GradientDrawable(); shape.setShape(GradientDrawable.OVAL); shape.setColor(fill); return shape;
    }
    private Button button(String label, Runnable action) {
        Button button = new Button(this); button.setText(label); button.setAllCaps(false); button.setMinHeight(dp(50)); button.setMaxLines(2);
        int resource = label.startsWith("扫码") ? getResources().getIdentifier("ic_scan", "drawable", getPackageName()) : label.equals("粘贴链接") ? android.R.drawable.ic_menu_edit : label.equals("验证连通") ? android.R.drawable.ic_popup_sync : 0;
        if (resource != 0) { android.graphics.drawable.Drawable icon = getDrawable(resource).mutate(); icon.setTint(button.getCurrentTextColor()); button.setCompoundDrawablesWithIntrinsicBounds(icon, null, null, null); button.setCompoundDrawablePadding(dp(8)); }
        button.setOnClickListener(v -> action.run()); return button;
    }
    private int dp(int value) { return Math.round(value * getResources().getDisplayMetrics().density); }

    private android.widget.ImageButton connectionMenuButton(String label, int tint) {
        android.widget.ImageButton button = new android.widget.ImageButton(this);
        button.setImageResource(getResources().getIdentifier("ic_more", "drawable", getPackageName()));
        button.setColorFilter(tint);
        android.util.TypedValue ripple = new android.util.TypedValue();
        if (getTheme().resolveAttribute(android.R.attr.selectableItemBackground, ripple, true))
            button.setBackgroundResource(ripple.resourceId);
        button.setContentDescription(label);
        button.setOnClickListener(view -> showDetailsMenu());
        return button;
    }

    private void mountSurface() {
        surface = new android.widget.FrameLayout(this);
        surface.setBackgroundColor(webBackgroundColor());
        boolean dark = (getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES;
        fallbackMenu = connectionMenuButton("连接菜单", dark ? Color.WHITE : Color.BLACK);
        surface.addView(fallbackMenu, new android.widget.FrameLayout.LayoutParams(dp(44), dp(44), android.view.Gravity.TOP | android.view.Gravity.RIGHT));
        surface.setOnApplyWindowInsetsListener((view, insets) -> { layoutFallbackMenu(insets); return insets; });
        surface.addOnLayoutChangeListener((view, l, t, r, b, oldL, oldT, oldR, oldB) -> layoutFallbackMenu(view.getRootWindowInsets()));
        setContentView(surface);
        surface.requestApplyInsets();
    }

    private void layoutFallbackMenu(WindowInsets insets) {
        android.graphics.Rect bars = new android.graphics.Rect();
        if (insets != null && android.os.Build.VERSION.SDK_INT >= 30)
            bars = WindowInsetsHelper.webInsets(insets);
        int width = surface.getWidth() - (insetWebView ? bars.left + bars.right : 0);
        boolean single = width <= dp(760) && getResources().getConfiguration().orientation != Configuration.ORIENTATION_LANDSCAPE;
        android.widget.FrameLayout.LayoutParams params = (android.widget.FrameLayout.LayoutParams) fallbackMenu.getLayoutParams();
        int top = bars.top + dp(single ? 6 : 0), right = bars.right + dp(12);
        if (top != params.topMargin || right != params.rightMargin) {
            params.topMargin = top;
            params.rightMargin = right;
            fallbackMenu.setLayoutParams(params);
        }
    }

    private void showSetup() {
        dismissZoomOverlay(true);
        setupView.animate().cancel();
        setupView.setAlpha(1f);
        if (setupView.getParent() == null)
            surface.addView(setupView, webShell == null ? 0 : 1, new android.widget.FrameLayout.LayoutParams(-1, -1));
    }

    private boolean hasWebRecovery() { return webGateway != null || hasWebFailure(); }

    private void renderConnectionMenu() {
        boolean fallback = hasWebRecovery() && !(webLoaded && webMenuReady) && !fallbackMenuDelayed;
        fallbackMenu.setVisibility(fallback ? View.VISIBLE : View.GONE);
        setupMenu.setVisibility(fallback ? View.INVISIBLE : View.VISIBLE);
    }

    private static void setTextIfChanged(TextView view, String text) {
        if (!android.text.TextUtils.equals(view.getText(), text)) view.setText(text);
    }

    private void renderSetupProgress() {
        if (setupProgressFramePending) return;
        setupProgressFramePending = true;
        // 网页资源可以连续上报，同一帧只绘制最后一次进度。
        android.view.Choreographer.getInstance().postFrameCallback(frameTime -> {
            setupProgressFramePending = false;
            if (!webLoaded && !isDestroyed() && !isFinishing()) render();
        });
    }

    private void render() {
        if (fallbackMenu != null) renderConnectionMenu();
        boolean loading = isConnecting();
        boolean canPair = claimID == null && (addingComputer || !rememberedComputer) && !paired;
        pairSection.setVisibility(canPair ? View.VISIBLE : View.GONE);
        scanButton.setEnabled(!busy && !decodingPhoto);
        scanButton.setAlpha(busy || decodingPhoto ? 0.55f : 1f);
        albumButton.setEnabled(!busy && !decodingPhoto);
        albumButton.setAlpha(busy || decodingPhoto ? 0.55f : 1f);
        boolean needsAuthorization = failure != null && failure.kind == FailureKind.AUTHORIZATION;
        setTextIfChanged(scanLabel, needsAuthorization ? "重新配对" : "扫码连接");
        scanButton.setContentDescription(needsAuthorization ? "重新配对" : "扫码");
        pairButton.setEnabled(!busy && claimID == null && invitation.length() > 0);
        pairButton.setVisibility(invitation.length() > 0 ? View.VISIBLE : View.GONE);
        verifyButton.setVisibility(paired && BuildConfig.TESTING ? View.VISIBLE : View.GONE);
        verifyButton.setEnabled(!busy);
        loginTailscaleButton.setVisibility(loginURL != null && !webLoaded && !hasWebFailure() ? View.VISIBLE : View.GONE);
        useAutoRouteButton.setVisibility(failure != null && !addingComputer && preferredEndpoint != null && !webLoaded && !hasWebFailure() ? View.VISIBLE : View.GONE);
        openRoutesButton.setVisibility(failure != null && failure.kind == FailureKind.CONNECTION && !addingComputer && rememberedComputer && preferredEndpoint == null && !webLoaded && !hasWebFailure() ? View.VISIBLE : View.GONE);
        boolean measured = loading && webView != null && !webLoaded && webDownload != null && webDownload.showsRing();
        boolean development = loading && !webLoaded && webDevelopmentProgress != null && webDownload == null;
        downloadRing.update(measured ? webDownload : null);
        progress.setVisibility(loading && !measured && !development ? View.VISIBLE : View.GONE);
        developmentRing.setVisibility(development ? View.VISIBLE : View.GONE);
        developmentCount.setVisibility(development ? View.VISIBLE : View.GONE);
        if (development) setTextIfChanged(developmentCount, "资源加载\n" + webDevelopmentProgress.completed + " 项");
        markIcon.setVisibility(loading ? View.INVISIBLE : View.VISIBLE);
        retryButton.setVisibility(!addingComputer && (rememberedComputer || loading) ? View.VISIBLE : View.GONE);
        setTextIfChanged(retryButton, loading ? "停止" : canReloadFailedWeb() ? "重新加载" : failure == null ? "连接" : "重新连接");
        // 为缓存入口保留位置，连接与停止使用同一行。
        cachedWebButton.setVisibility(addingComputer || !rememberedComputer ? View.GONE : hasCachedWeb && !loading ? View.VISIBLE : View.INVISIBLE);
        cancelAddButton.setVisibility(addingComputer ? View.VISIBLE : View.GONE);
        retryButton.setEnabled(true);
        codeView.setVisibility(claimID != null ? View.VISIBLE : View.GONE);
        String status = statusText();
        if (!android.text.TextUtils.equals(statusPill.getText(), status)) {
            statusPill.setText(status);
            ((GradientDrawable) statusDot.getBackground()).setColor(status.equals("连接中") || claimID != null ? accentColor : idleDotColor);
        }
        setTextIfChanged(computerState, heroTitle());
        setTextIfChanged(detail, heroDetail());
        detail.setVisibility(detail.length() > 0 ? View.VISIBLE : View.GONE);
        setTextIfChanged(error, failure == null ? "" : failure.detail);
        error.setVisibility(failure == null ? View.GONE : View.VISIBLE);
    }

    private boolean isConnecting() { return busy || claimID != null || ((paired || webGateway != null) && !webLoaded && !hasWebFailure()); }

    private boolean hasWebFailure() { HomeFailure current = failure; return current != null && current.kind.retriesWeb(); }
    private boolean canReloadFailedWeb() { return hasWebFailure() && webView != null; }

    private void retryComputer() {
        stopNetwork(true);
        reconnectPaused = false;
        restoreComputer();
    }

    private void showFailure(FailureKind kind, String detail) {
        failure = new HomeFailure(kind, detail);
        render();
    }

    private void scanConnection(int request) {
        photoDecodeGeneration++;
        decodingPhoto = false;
        if (request == SCAN_PAIR) {
            reconnectPaused = true;
            stopNetwork(true);
        }
        startActivityForResult(new Intent(this, ScannerActivity.class), request);
    }

    private void pickQrFromAlbum(int request) {
        photoDecodeGeneration++;
        decodingPhoto = false;
        if (request == PICK_QR_PAIR) {
            reconnectPaused = true;
            stopNetwork(true);
        }
        try {
            startActivityForResult(ScannerActivity.buildImagePickerIntent(this), request);
        } catch (Exception e) {
            android.widget.Toast.makeText(this, "未找到可用的相册或图片选择器", android.widget.Toast.LENGTH_LONG).show();
        }
    }

    private String heroTitle() {
        if (claimID != null) return "等待电脑确认";
        if (!webLoaded && !hasWebFailure() && webGateway != null) return webLoadingStage;
        if (busy) return lanDiscovering ? "正在局域网查找电脑…" : paired ? "正在验证电脑授权" : "正在连接电脑";
        if (failure != null) return failure.kind.title;
        if (addingComputer) return "添加电脑";
        if (rememberedComputer) return ConnectionStore.label(savedComputers.current());
        return "连接电脑";
    }

    private String heroDetail() {
        if (claimID != null) return "在电脑上核对校验码，并允许这台手机访问";
        if (!webLoaded && !hasWebFailure() && webGateway != null) {
            String note = unversionedComputerWeb && !hasCachedWeb ? "\n电脑未提供离线包（开发版或旧版），首次资源较多" : "";
            if (webDownload != null) return webDownload.detail() + note;
            if (webDevelopmentProgress != null) return webDevelopmentProgress.detail() + note;
            return computerHost("页面准备好后自动进入") + note;
        }
        if (busy) return lanDiscovering ? "正在扫描局域网中已配对的电脑" : computerHost("正在准备与电脑的连接");
        if (failure != null) return computerHost("");
        if (!addingComputer && rememberedComputer) {
            JSONObject computer = savedComputers.current();
            return computer.optString("name").isEmpty() ? "已保存的电脑" : ConnectionStore.address(computer);
        }
        return "在电脑上的 WeQ 生成配对码，扫码、选图或粘贴链接即可连接";
    }

    private String computerHost(String fallback) {
        try { String host = new URI(endpoint).getHost(); return host == null ? fallback : host; }
        catch (Exception ignored) { return fallback; }
    }

    private String statusText() {
        if (claimID != null) return "等待批准";
        if (!addingComputer && (rememberedComputer || paired)) return "已配对";
        return isConnecting() ? "连接中" : "未配对";
    }

    private void forgetComputer(JSONObject computer) {
        String id = ConnectionStore.id(computer);
        if (!id.equals(savedComputers.selected)) return;
        new android.app.AlertDialog.Builder(this).setTitle("删除电脑？")
            .setMessage("将移除本机的「" + ConnectionStore.label(computer) + "」和对应缓存。电脑上的设备授权不会撤销。")
            .setNegativeButton("取消", null)
            .setPositiveButton("删除电脑", (dialog, which) -> {
                if (id.equals(savedComputers.selected)) forgetSelectedComputer();
            }).show();
    }

    private void saveComputers(ConnectionStore.Catalog catalog) throws Exception {
        if (!ensureCredentialsLoaded(false)) throw new Exception("无法读取已保存的电脑凭据。");
        ConnectionStore.save(this, catalog);
        savedComputers = catalog;
        rememberedComputer = catalog.current() != null;
        updateCachedWebAvailability();
    }

    private boolean ensureCredentialsLoaded(boolean allowResetOnCorruption) {
        if (credentialsReadable) return true;
        try {
            savedComputers = ConnectionStore.load(this, getPreferences(MODE_PRIVATE).getString("networkState", ""));
            credentialsReadable = true;
            rememberedComputer = savedComputers.current() != null;
            useSavedNetwork();
            updateCachedWebAvailability();
            return true;
        } catch (Exception ignored) {
            if (allowResetOnCorruption) {
                savedComputers = new ConnectionStore.Catalog();
                credentialsReadable = true;
                rememberedComputer = false;
                useSavedNetwork();
                updateCachedWebAvailability();
                return true;
            }
            return false;
        }
    }

    private void useSavedNetwork() {
        JSONObject computer = savedComputers.current();
        preferredEndpoint = ConnectionStore.validPreferredEndpoint(computer);
        String identity = computer == null ? null : ConnectionStore.validEnrollment(computer.optString("enrollment"));
        networkDirectory = identity == null || testControl != null ? null : new java.io.File(new java.io.File(getNoBackupFilesDir(), "tailnet"), identity).getAbsolutePath();
    }

    private String enrollmentState() {
        String directory = networkDirectory;
        return directory == null ? null : new java.io.File(directory).getName();
    }

    private void deleteDirectory(java.io.File target) {
        if (target == null || !target.exists()) return;
        java.io.File[] children = target.listFiles();
        if (children != null) {
            for (java.io.File child : children) deleteDirectory(child);
        }
        target.delete();
    }

    private boolean forgetSelectedComputer() {
        JSONObject computer = savedComputers.current();
        if (computer == null) return false;
        reconnectPaused = true;
        disconnectNetwork();
        try { saveComputers(savedComputers.removeSelected()); }
        catch (Exception e) { showFailure(FailureKind.VERIFICATION, "无法移除本机保存的电脑，请重试。"); return false; }
        useSavedNetwork();
        final String removed = ConnectionStore.id(computer), directory = webCodeDirectory();
        final String removedEnrollment = ConnectionStore.validEnrollment(computer.optString("enrollment"));
        boolean stillReferenced = false;
        if (removedEnrollment != null) {
            for (JSONObject other : savedComputers.computers) {
                if (removedEnrollment.equals(ConnectionStore.validEnrollment(other.optString("enrollment")))) {
                    stillReferenced = true;
                    break;
                }
            }
        }
        final java.io.File staleTailnet = removedEnrollment != null && !stillReferenced
            ? new java.io.File(new java.io.File(getNoBackupFilesDir(), "tailnet"), removedEnrollment) : null;
        final Future<?> pendingClose = closing;
        cacheWorker.execute(() -> {
            if (pendingClose != null) {
                try { pendingClose.get(); } catch (Exception ignored) { }
            }
            Androidnet.clearComputerCache(directory, removed);
            deleteDirectory(staleTailnet);
        });
        render();
        return true;
    }

    private void selectComputer(String id) throws Exception {
        saveComputers(savedComputers.select(id));
        addingComputer = false;
        disconnectNetwork();
        useSavedNetwork();
    }

    private void switchComputer(String id) {
        if (pairingInProgress || id.equals(savedComputers.selected)) return;
        try { selectComputer(id); reconnectPaused = false; restoreComputer(); }
        catch (Exception e) { showFailure(FailureKind.VERIFICATION, "无法切换电脑，请重试。"); }
    }

    private void beginAddingComputer() {
        if (pairingInProgress || addingComputer) return;
        reconnectPaused = true;
        addingComputer = true;
        disconnectNetwork();
        useSavedNetwork();
    }

    private void showComputerMenu(View anchor, int errorColor) {
        android.widget.PopupMenu popup = new android.widget.PopupMenu(this, anchor, android.view.Gravity.START);
        android.view.Menu menu = popup.getMenu();
        for (JSONObject computer : savedComputers.computers) {
            String id = ConnectionStore.id(computer);
            menu.add(1, android.view.Menu.NONE, android.view.Menu.NONE, ConnectionStore.label(computer))
                .setCheckable(true).setChecked(id.equals(savedComputers.selected)).setEnabled(!pairingInProgress)
                .setOnMenuItemClickListener(item -> { switchComputer(id); return true; });
        }
        menu.setGroupCheckable(1, true, true);
        menu.add("添加电脑").setEnabled(!pairingInProgress && !addingComputer)
            .setOnMenuItemClickListener(item -> { beginAddingComputer(); return true; });
        JSONObject current = savedComputers.current();
        if (current != null && !addingComputer) {
            String id = ConnectionStore.id(current);
            menu.add("更新连接资料").setOnMenuItemClickListener(item -> {
                if (id.equals(savedComputers.selected)) scanConnection(SCAN_UPDATE);
                return true;
            });
            menu.add("重命名当前电脑").setOnMenuItemClickListener(item -> { renameComputer(ConnectionStore.id(current)); return true; });
            android.text.SpannableString remove = new android.text.SpannableString("删除当前电脑");
            remove.setSpan(new android.text.style.ForegroundColorSpan(errorColor), 0, remove.length(), 0);
            menu.add(remove).setOnMenuItemClickListener(item -> { forgetComputer(current); return true; });
        }
        popup.show();
    }

    void showConnectionMenu() {
        if (webView == null || !webLoaded || isFinishing()) return;
        showDetailsMenu();
    }
    private String displayedEndpoint() {
        return activeEndpoint != null && !activeEndpoint.isEmpty() ? activeEndpoint : endpoint;
    }
    private boolean unversionedComputerWeb;
    private String connectionDetails() {
        String checked = health.checkedAt == 0 ? "尚未验证" : java.text.DateFormat.getTimeInstance().format(new java.util.Date(health.checkedAt));
        String latency = health.latency == null ? "—" : health.latency + " ms";
        String build = "未知";
        try { build = Long.toString(android.os.Build.VERSION.SDK_INT >= 28 ? getPackageManager().getPackageInfo(getPackageName(), 0).getLongVersionCode() : getPackageManager().getPackageInfo(getPackageName(), 0).versionCode); } catch (Exception ignored) { }
        String shown = displayedEndpoint();
        String mode = preferredEndpoint == null ? "自动（并发探测）" : "已固定：" + preferredEndpoint;
        JSONObject current = savedComputers.current();
        if (preferredEndpoint != null && current != null && !ConnectionStore.availableEndpoints(current).contains(preferredEndpoint)) {
            mode += "（电脑当前未上报）";
        }
        String webReleaseNote = unversionedComputerWeb ? "\n页面版本：开发版或旧版（无离线包，首次加载较多）" : "";
        return "连接：" + (node == null ? "未连接" : health.status()) + "\n电脑：" + (shown != null ? shown : rememberedComputer ? ConnectionStore.label(current) : "未选择")
            + "\n连接方式：" + connectionRoute
            + "\n选路模式：" + mode
            + "\n" + networkState.getText()
            + "\n最近成功：" + checked + "\n请求耗时：" + latency
            + webReleaseNote
            + "\nWeQ Remote " + appVersion + " (" + build + ") / Android " + android.os.Build.VERSION.RELEASE;
    }
    private void openTailscaleLogin() {
        String safe = safeLogin(loginURL);
        if (safe == null) return;
        try { startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse(safe)).addCategory(Intent.CATEGORY_BROWSABLE)); }
        catch (android.content.ActivityNotFoundException missing) { android.widget.Toast.makeText(this, "未找到可用浏览器", android.widget.Toast.LENGTH_LONG).show(); }
    }
    private void showRoutesDialog() {
        if (!visible || isFinishing() || isDestroyed()) return;
        JSONObject current = savedComputers.current();
        if (current == null || addingComputer) return;
        LinearLayout content = new LinearLayout(this);
        content.setOrientation(LinearLayout.VERTICAL);
        content.setPadding(dp(24), dp(12), dp(24), dp(8));
        android.widget.ScrollView scroll = new android.widget.ScrollView(this);
        scroll.addView(content);
        android.app.AlertDialog dialog = new android.app.AlertDialog.Builder(this)
            .setTitle("连接方式与地址")
            .setView(scroll)
            .setPositiveButton("添加地址", null)
            .setNeutralButton("刷新并探测", null)
            .setNegativeButton("关闭", null)
            .create();
        Runnable paint = () -> {
            JSONObject latest = savedComputers.current();
            if (latest == null) { dialog.dismiss(); return; }
            java.util.List<String> reported = ConnectionStore.reportedEndpoints(latest);
            java.util.List<String> manual = ConnectionStore.manualEndpoints(latest);
            Button probeButton = dialog.getButton(android.app.AlertDialog.BUTTON_NEUTRAL);
            if (probeButton != null) {
                probeButton.setEnabled(!probingRoutes && !switchingRoute && !pairingInProgress);
                probeButton.setText(probingRoutes ? "刷新中…" : "刷新并探测");
            }
            Button addButton = dialog.getButton(android.app.AlertDialog.BUTTON_POSITIVE);
            if (addButton != null) {
                addButton.setEnabled(!probingRoutes && !switchingRoute && !pairingInProgress && manual.size() < ConnectionStore.MAX_MANUAL_ENDPOINTS);
            }
            content.removeAllViews();
            String hintText = routeSwitchError != null ? routeSwitchError
                : switchingRoute ? (lanDiscovering ? "正在局域网查找电脑…" : "正在切换连接…")
                : routeRefreshNotice != null ? routeRefreshNotice
                : "默认自动探测局域网与 Tailscale。点「刷新并探测」可测速、同步电脑最新地址并搜索局域网新地址。";
            TextView hint = text(hintText, 13);
            hint.setTextColor(routeSwitchError != null ? Color.rgb(198, 40, 40)
                : switchingRoute ? Color.GRAY
                : routeRefreshNotice != null ? (routeRefreshNoticeWarning ? Color.rgb(198, 40, 40) : Color.rgb(21, 128, 61))
                : Color.GRAY);
            LinearLayout.LayoutParams hintParams = new LinearLayout.LayoutParams(-1, -2);
            hintParams.bottomMargin = dp(8);
            content.addView(hint, hintParams);

            java.util.List<String> list = new java.util.ArrayList<>(ConnectionStore.availableEndpoints(latest));
            if (preferredEndpoint != null && !list.contains(preferredEndpoint)) list.add(preferredEndpoint);
            boolean hasReachableProbe = false;
            for (String candidate : list) {
                RouteProbeEntry probe = routeProbes.get(candidate);
                if (probe != null && probe.ok) { hasReachableProbe = true; break; }
            }
            if (preferredEndpoint == null && (!online || node == null) && hasReachableProbe && !probingRoutes && !switchingRoute && !pairingInProgress) {
                Button reconnectNow = button("立即重连（自动选路）", () -> {
                    if (webGateway == null) dialog.dismiss();
                    selectRoutePreference(null, webGateway != null);
                });
                reconnectNow.setTextColor(accentColor);
                LinearLayout.LayoutParams reconnectParams = new LinearLayout.LayoutParams(-1, -2);
                reconnectParams.bottomMargin = dp(6);
                content.addView(reconnectNow, reconnectParams);
            }

            Button autoBtn = routeChoiceButton(
                (preferredEndpoint == null ? "● " : "○ ") + "自动（并发探测，推荐）",
                !switchingRoute && !pairingInProgress,
                () -> {
                    if (webGateway == null) dialog.dismiss();
                    selectRoutePreference(null, webGateway != null);
                });
            content.addView(autoBtn, new LinearLayout.LayoutParams(-1, -2));

            TextView pinHint = text("点击下方单条地址会固定连接，连不上时不会自动切换。仅重连请点上方「自动」。", 12);
            pinHint.setTextColor(Color.GRAY);
            LinearLayout.LayoutParams pinHintParams = new LinearLayout.LayoutParams(-1, -2);
            pinHintParams.topMargin = dp(8);
            pinHintParams.bottomMargin = dp(4);
            content.addView(pinHint, pinHintParams);

            String live = displayedEndpoint();
            for (String candidate : list) {
                boolean selected = candidate.equals(preferredEndpoint);
                boolean inUse = node != null && online && candidate.equals(live);
                boolean isManual = manual.contains(candidate);
                boolean missing = !isManual && !reported.contains(candidate);
                StringBuilder line = new StringBuilder();
                line.append(selected ? "● " : "○ ").append(Invitation.routeKind(candidate));
                if (inUse) line.append("（使用中）");
                if (isManual) line.append("（手动）");
                if (missing) line.append("（电脑当前未上报）");
                RouteProbeEntry probe = routeProbes.get(candidate);
                if ((probingRoutes || probingEndpoints.contains(candidate)) && probe == null) line.append("，探测中…");
                else if (probe != null) {
                    if (probe.ok) {
                        line.append("，").append(probe.latencyMs).append(" ms")
                            .append(probe.connectMs != null ? "（建连 " + probe.connectMs + " ms）" : "（含建连）");
                    } else line.append("，").append(probe.error);
                }
                line.append("\n").append(candidate);
                Button item = routeChoiceButton(line.toString(), !switchingRoute && !pairingInProgress, () -> {
                    if (candidate.equals(preferredEndpoint) && node != null && online) return;
                    if (webGateway == null) dialog.dismiss();
                    selectRoutePreference(candidate, webGateway != null);
                });
                if (isManual) {
                    LinearLayout row = new LinearLayout(this);
                    row.setOrientation(LinearLayout.HORIZONTAL);
                    row.setGravity(android.view.Gravity.CENTER_VERTICAL);
                    row.addView(item, new LinearLayout.LayoutParams(0, -2, 1));
                    Button remove = new Button(this);
                    remove.setText("移除");
                    remove.setAllCaps(false);
                    remove.setMinWidth(0);
                    remove.setMinimumWidth(0);
                    remove.setPadding(dp(10), 0, dp(10), 0);
                    remove.setTextColor(Color.rgb(198, 40, 40));
                    remove.setEnabled(!probingRoutes && !switchingRoute && !pairingInProgress);
                    remove.setOnClickListener(v -> removeManualEndpoint(candidate));
                    LinearLayout.LayoutParams removeParams = new LinearLayout.LayoutParams(-2, dp(48));
                    removeParams.leftMargin = dp(4);
                    row.addView(remove, removeParams);
                    content.addView(row, new LinearLayout.LayoutParams(-1, -2));
                } else {
                    content.addView(item, new LinearLayout.LayoutParams(-1, -2));
                }
            }
        };
        refreshRoutesDialog = paint;
        dialog.setOnDismissListener(d -> {
            if (refreshRoutesDialog == paint) {
                refreshRoutesDialog = null;
                routeRefreshNotice = null;
                routeRefreshNoticeWarning = false;
            }
        });
        dialog.setOnShowListener(d -> {
            Button probeButton = dialog.getButton(android.app.AlertDialog.BUTTON_NEUTRAL);
            probeButton.setOnClickListener(v -> probeAllRoutes());
            Button addButton = dialog.getButton(android.app.AlertDialog.BUTTON_POSITIVE);
            addButton.setOnClickListener(v -> showAddRouteDialog());
        });
        paint.run();
        dialog.show();
    }
    private void showAddRouteDialog() {
        JSONObject current = savedComputers.current();
        if (current == null || probingRoutes || switchingRoute || pairingInProgress) return;
        boolean hasPin = ConnectionStore.hasFingerprint(current);
        boolean canEmbed = ConnectionStore.allowsEmbedded(current);
        LinearLayout content = new LinearLayout(this);
        content.setOrientation(LinearLayout.VERTICAL);
        content.setPadding(dp(24), dp(12), dp(24), dp(8));

        EditText input = new EditText(this);
        input.setHint(hasPin ? "例如 192.168.1.8:7691" : "例如 http://100.64.0.1:7691");
        input.setSingleLine(true);
        input.setTypeface(android.graphics.Typeface.MONOSPACE);
        input.setInputType(android.text.InputType.TYPE_CLASS_TEXT | android.text.InputType.TYPE_TEXT_VARIATION_URI | android.text.InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        input.setImeOptions(android.view.inputmethod.EditorInfo.IME_ACTION_DONE);
        content.addView(input, new LinearLayout.LayoutParams(-1, -2));

        String guide = hasPin && canEmbed
            ? "支持局域网私有 IPv4 或 Tailscale 地址，省略协议默认 https://，内嵌 Tailscale 请以 http:// 开头。会复用当前电脑的证书指纹与授权。"
            : hasPin
                ? "支持局域网私有 IPv4 或系统 Tailscale 地址，省略协议默认 https://。会复用当前电脑的证书指纹与授权。"
                : "当前为旧版内嵌配对，仅支持 http://100.64.x.x:端口 地址。";
        TextView hint = text(guide, 12);
        hint.setTextColor(Color.GRAY);
        LinearLayout.LayoutParams hintParams = new LinearLayout.LayoutParams(-1, -2);
        hintParams.topMargin = dp(8);
        content.addView(hint, hintParams);

        TextView err = text("", 12);
        err.setTextColor(Color.rgb(198, 40, 40));
        err.setVisibility(View.GONE);
        LinearLayout.LayoutParams errParams = new LinearLayout.LayoutParams(-1, -2);
        errParams.topMargin = dp(8);
        content.addView(err, errParams);

        android.app.AlertDialog dialog = new android.app.AlertDialog.Builder(this)
            .setTitle("添加电脑地址")
            .setView(content)
            .setNegativeButton("取消", null)
            .setPositiveButton("添加", null)
            .create();
        Runnable submit = () -> {
            String message = addManualEndpoint(input.getText().toString());
            if (message != null) {
                err.setText(message);
                err.setVisibility(View.VISIBLE);
            } else {
                dialog.dismiss();
            }
        };
        input.addTextChangedListener(new android.text.TextWatcher() {
            public void beforeTextChanged(CharSequence s, int start, int count, int after) { }
            public void onTextChanged(CharSequence s, int start, int before, int count) { err.setVisibility(View.GONE); }
            public void afterTextChanged(android.text.Editable s) { }
        });
        input.setOnEditorActionListener((v, action, event) -> {
            if (action == android.view.inputmethod.EditorInfo.IME_ACTION_DONE) { submit.run(); return true; }
            return false;
        });
        dialog.setOnShowListener(d -> {
            Button ok = dialog.getButton(android.app.AlertDialog.BUTTON_POSITIVE);
            ok.setOnClickListener(v -> submit.run());
        });
        dialog.show();
    }
    private void syncManualEndpointsToLiveClient(Client target, java.util.List<String> manual, boolean useEmbedded) {
        if (target == null) return;
        final String manualJson = manual == null || manual.isEmpty() ? "" : new org.json.JSONArray(manual).toString();
        routeSyncWorker.execute(() -> target.setManualEndpoints(manualJson, useEmbedded));
    }
    private String addManualEndpoint(String raw) {
        JSONObject current = savedComputers.current();
        if (current == null || probingRoutes || pairingInProgress || switchingRoute) return "当前状态暂时无法添加地址。";
        final String normalized;
        try {
            normalized = Invitation.normalizeManualEndpoint(raw, ConnectionStore.hasFingerprint(current), ConnectionStore.allowsEmbedded(current));
        } catch (IllegalArgumentException e) {
            return e.getMessage();
        }
        if (ConnectionStore.availableEndpoints(current).contains(normalized)) {
            return "该地址已在列表中。";
        }
        if (ConnectionStore.manualEndpoints(current).size() >= ConnectionStore.MAX_MANUAL_ENDPOINTS) {
            return "最多添加 " + ConnectionStore.MAX_MANUAL_ENDPOINTS + " 个手动地址。";
        }
        try {
            JSONObject updated = ConnectionStore.addManualEndpoint(current, normalized);
            saveComputers(savedComputers.save(updated, false));
            routeSwitchError = null;
            routeRefreshNotice = null;
            routeRefreshNoticeWarning = false;
            syncManualEndpointsToLiveClient(node, ConnectionStore.manualEndpoints(updated), ConnectionStore.allowsEmbedded(updated));
            if (refreshRoutesDialog != null) refreshRoutesDialog.run();
            probeSingleEndpoint(normalized);
            return null;
        } catch (Exception e) {
            return "无法保存手动地址。";
        }
    }
    private void removeManualEndpoint(String target) {
        JSONObject current = savedComputers.current();
        if (current == null || probingRoutes || pairingInProgress || switchingRoute) return;
        if (!ConnectionStore.manualEndpoints(current).contains(target)) return;
        boolean wasPreferred = target.equals(preferredEndpoint);
        boolean wasActive = node != null && target.equals(displayedEndpoint());
        try {
            JSONObject updated = ConnectionStore.removeManualEndpoint(current, target);
            saveComputers(savedComputers.save(updated, false));
            routeProbes.remove(target);
            probingEndpoints.remove(target);
            routeSwitchError = null;
            routeRefreshNotice = null;
            routeRefreshNoticeWarning = false;
            if (wasPreferred) preferredEndpoint = null;
            syncManualEndpointsToLiveClient(node, ConnectionStore.manualEndpoints(updated), ConnectionStore.allowsEmbedded(updated));
            if (refreshRoutesDialog != null) refreshRoutesDialog.run();
            if (wasPreferred || (wasActive && preferredEndpoint == null)) {
                selectRoutePreference(null, webGateway != null, true);
            }
        } catch (Exception e) {
            routeSwitchError = "无法移除手动地址。";
            if (refreshRoutesDialog != null) refreshRoutesDialog.run();
        }
    }
    private void probeSingleEndpoint(String candidate) {
        JSONObject current = savedComputers.current();
        if (current == null) return;
        final String credential = current.optString("token", "");
        final String pin = current.optString("fingerprint", "");
        final boolean useEmbedded = ConnectionStore.allowsEmbedded(current);
        final boolean isManual = ConnectionStore.manualEndpoints(current).contains(candidate);
        final String rawEndpoints = new org.json.JSONArray().put(candidate).toString();
        final String identity = ConnectionStore.validEnrollment(current.optString("enrollment"));
        final String directory = identity == null ? new java.io.File(getNoBackupFilesDir(), "tailnet").getAbsolutePath()
            : new java.io.File(new java.io.File(getNoBackupFilesDir(), "tailnet"), identity).getAbsolutePath();
        final String selectedID = ConnectionStore.id(current);
        routeProbes.remove(candidate);
        probingEndpoints.add(candidate);
        if (refreshRoutesDialog != null) refreshRoutesDialog.run();
        probeWorker.execute(() -> {
            String raw = tailscale.probeRoutes(directory, rawEndpoints, pin, credential, 8000);
            RouteProbeEntry entry = null;
            JSONObject mergedCatalog = null;
            String rawCatalogJson = null;
            try {
                org.json.JSONArray array = new org.json.JSONArray(raw);
                if (array.length() > 0) {
                    JSONObject row = array.getJSONObject(0);
                    Long connectMs = row.has("connectMs") && !row.isNull("connectMs") ? row.getLong("connectMs") : null;
                    boolean ok = row.optBoolean("ok", false);
                    entry = new RouteProbeEntry(ok, row.optLong("latencyMs", 0), connectMs, row.optString("error", ""));
                    JSONObject catalog = ok ? row.optJSONObject("connectionRoutes") : null;
                    if (catalog != null) {
                        rawCatalogJson = catalog.toString();
                        String merged = Androidnet.mergeRouteCatalog(rawCatalogJson, candidate, pin, useEmbedded, !isManual);
                        if (!merged.isEmpty()) mergedCatalog = new JSONObject(merged);
                    }
                }
            } catch (Exception ignored) { }
            final RouteProbeEntry result = entry;
            final JSONObject finalCatalog = mergedCatalog;
            final String finalRawCatalog = rawCatalogJson;
            main.post(() -> {
                probingEndpoints.remove(candidate);
                if (result == null || !selectedID.equals(savedComputers.selected)) {
                    if (refreshRoutesDialog != null) refreshRoutesDialog.run();
                    return;
                }
                if (finalCatalog != null && applyProbedCatalog(finalCatalog, finalRawCatalog, credential, pin, useEmbedded)) {
                    routeRefreshNotice = "已从电脑同步最新地址列表";
                    routeRefreshNoticeWarning = false;
                }
                JSONObject latest = savedComputers.current();
                if (latest == null) return;
                if (ConnectionStore.availableEndpoints(latest).contains(candidate)) {
                    routeProbes.put(candidate, result);
                }
                if (refreshRoutesDialog != null) refreshRoutesDialog.run();
            });
        });
    }
    private boolean applyProbedCatalog(JSONObject mergedCatalog, String rawCatalogJson, String credential, String knownPin, boolean useEmbedded) {
        JSONObject latest = savedComputers.current();
        if (latest == null || mergedCatalog == null || !credential.equals(ConnectionStore.id(latest))) return false;
        java.util.List<String> previousReported = ConnectionStore.reportedEndpoints(latest);
        String previousPin = latest.optString("fingerprint", "");
        java.util.List<String> nextReported = new java.util.ArrayList<>();
        org.json.JSONArray arr = mergedCatalog.optJSONArray("endpoints");
        if (arr == null || arr.length() == 0) return false;
        for (int i = 0; i < arr.length(); i++) {
            String item = arr.optString(i, "");
            if (!item.isEmpty()) nextReported.add(item);
        }
        String nextPin = mergedCatalog.optString("fingerprint", previousPin);
        boolean changed = !previousReported.equals(nextReported) || !Objects.equals(previousPin, nextPin);
        if (changed) {
            try {
                // 离线态下本地成员变量可能为空，先补齐再交由 saveConnectionRoutes 统一校验并落盘。
                if (connectionRoutes == null && !previousReported.isEmpty()) {
                    connectionRoutes = new org.json.JSONArray(previousReported).toString();
                }
                saveConnectionRoutes(mergedCatalog, credential);
            } catch (Exception ignored) {
                return false;
            }
        }
        final Client liveClient = node;
        final String liveEntry = endpoint;
        if (liveClient != null && liveEntry != null && rawCatalogJson != null && credential.equals(token)) {
            routeSyncWorker.execute(() -> liveClient.refreshRoutes(liveEntry, credential, knownPin, rawCatalogJson, useEmbedded));
        }
        return changed;
    }
    private boolean isNonFatalRouteError(Exception e) {
        String message = e == null ? null : e.getMessage();
        if (message == null) return true;
        return !message.contains("设备未授权") && !message.contains("不兼容");
    }
    private void cancelRouteDiscovery() {
        LanDiscovery.CancelToken previous = routeDiscoveryCancel;
        routeDiscoveryCancel = new LanDiscovery.CancelToken();
        if (previous != null) previous.cancel();
    }
    private void cancelProbeDiscovery() {
        LanDiscovery.CancelToken previous = probeDiscoveryCancel;
        probeDiscoveryCancel = new LanDiscovery.CancelToken();
        if (previous != null) previous.cancel();
    }
    private boolean tryDiscoverAndSelect(Client client, String pin, java.util.Collection<String> triedEndpoints, long timeoutMillis, LanDiscovery.CancelToken cancelToken) throws Exception {
        if (client == null || pin == null || pin.isEmpty() || (cancelToken != null && cancelToken.isCancelled())) return false;
        main.post(() -> {
            if (cancelToken != null && cancelToken.isCancelled()) return;
            lanDiscovering = true;
            render();
            if (refreshRoutesDialog != null) refreshRoutesDialog.run();
        });
        try {
            LanDiscovery.DiscoveryResult result = AndroidLanDiscovery.discover(getApplicationContext(), pin, LanDiscovery.DEFAULT_TIMEOUT_MS, cancelToken);
            if (cancelToken != null && cancelToken.isCancelled()) return false;
            java.util.List<String> candidates = LanDiscovery.filterNewCandidates(result.endpoints, triedEndpoints);
            if (candidates.isEmpty()) return false;
            try {
                client.selectDiscoveredRoutes(new org.json.JSONArray(candidates).toString(), timeoutMillis);
                return true;
            } catch (Exception e) {
                if (!isNonFatalRouteError(e)) throw e;
                return false;
            }
        } finally {
            main.post(() -> {
                if (lanDiscovering) {
                    lanDiscovering = false;
                    render();
                    if (refreshRoutesDialog != null) refreshRoutesDialog.run();
                }
            });
        }
    }
    private Button routeChoiceButton(String label, boolean enabled, Runnable action) {
        Button button = new Button(this);
        button.setText(label);
        button.setAllCaps(false);
        button.setGravity(android.view.Gravity.START | android.view.Gravity.CENTER_VERTICAL);
        button.setMinHeight(dp(52));
        button.setEnabled(enabled);
        button.setTextAlignment(View.TEXT_ALIGNMENT_VIEW_START);
        button.setOnClickListener(v -> action.run());
        return button;
    }
    private void probeAllRoutes() {
        JSONObject current = savedComputers.current();
        if (current == null || probingRoutes || switchingRoute || pairingInProgress) return;
        java.util.List<String> list = new java.util.ArrayList<>(ConnectionStore.availableEndpoints(current));
        if (preferredEndpoint != null && !list.contains(preferredEndpoint)) list.add(preferredEndpoint);
        if (list.isEmpty()) return;
        final String credential = current.optString("token", "");
        final String pin = current.optString("fingerprint", "");
        final boolean useEmbedded = ConnectionStore.allowsEmbedded(current);
        final java.util.Set<String> manualSet = new java.util.HashSet<>(ConnectionStore.manualEndpoints(current));
        final String rawEndpoints = new org.json.JSONArray(list).toString();
        final String identity = ConnectionStore.validEnrollment(current.optString("enrollment"));
        final String directory = identity == null ? new java.io.File(getNoBackupFilesDir(), "tailnet").getAbsolutePath()
            : new java.io.File(new java.io.File(getNoBackupFilesDir(), "tailnet"), identity).getAbsolutePath();
        final String selectedID = ConnectionStore.id(current);
        final int probeGen = ++probeGeneration;
        cancelProbeDiscovery();
        final LanDiscovery.CancelToken discoveryCancel = probeDiscoveryCancel;
        probingRoutes = true;
        routeSwitchError = null;
        routeRefreshNotice = "正在探测已有地址与扫描局域网…";
        routeRefreshNoticeWarning = false;
        for (String ep : list) routeProbes.remove(ep);
        if (refreshRoutesDialog != null) refreshRoutesDialog.run();
        probeWorker.execute(() -> {
            Future<LanDiscovery.DiscoveryResult> discoveryFuture = !pin.isEmpty()
                ? discoveryWorker.submit(() -> AndroidLanDiscovery.discover(getApplicationContext(), pin, LanDiscovery.DEFAULT_TIMEOUT_MS, discoveryCancel))
                : null;
            String raw = tailscale.probeRoutes(directory, rawEndpoints, pin, credential, 8000);
            java.util.Map<String, RouteProbeEntry> results = new java.util.HashMap<>();
            String bestCatalogJson = null;
            String bestCatalogSource = null;
            boolean bestSourceManual = false;
            try {
                org.json.JSONArray array = new org.json.JSONArray(raw);
                for (int i = 0; i < array.length(); i++) {
                    JSONObject row = array.getJSONObject(i);
                    String ep = row.getString("endpoint");
                    boolean ok = row.optBoolean("ok", false);
                    Long connectMs = row.has("connectMs") && !row.isNull("connectMs") ? row.getLong("connectMs") : null;
                    results.put(ep, new RouteProbeEntry(ok, row.optLong("latencyMs", 0), connectMs, row.optString("error", "")));
                    if (ok && bestCatalogJson == null) {
                        JSONObject catalog = row.optJSONObject("connectionRoutes");
                        if (catalog != null) {
                            bestCatalogJson = catalog.toString();
                            bestCatalogSource = ep;
                            bestSourceManual = manualSet.contains(ep);
                        }
                    }
                }
            } catch (Exception ignored) { }

            final java.util.Map<String, RouteProbeEntry> round1Snapshot = new java.util.HashMap<>(results);
            main.post(() -> {
                if (probeGen != probeGeneration || !selectedID.equals(savedComputers.selected)) return;
                JSONObject latest = savedComputers.current();
                java.util.Set<String> keep = new java.util.HashSet<>();
                if (latest != null) keep.addAll(ConnectionStore.availableEndpoints(latest));
                if (preferredEndpoint != null) keep.add(preferredEndpoint);
                for (java.util.Map.Entry<String, RouteProbeEntry> entry : round1Snapshot.entrySet()) {
                    if (keep.contains(entry.getKey())) routeProbes.put(entry.getKey(), entry.getValue());
                }
                if (refreshRoutesDialog != null) refreshRoutesDialog.run();
            });

            LanDiscovery.DiscoveryResult discoveryResult = LanDiscovery.DiscoveryResult.empty(LanDiscovery.DiscoveryStatus.OK);
            if (discoveryFuture != null) {
                try {
                    LanDiscovery.DiscoveryResult got = discoveryFuture.get();
                    if (got != null) discoveryResult = got;
                } catch (Exception ignored) {
                    discoveryResult = LanDiscovery.DiscoveryResult.empty(LanDiscovery.DiscoveryStatus.FAILED);
                }
            }
            java.util.List<String> discoveredNewList = LanDiscovery.filterNewCandidates(discoveryResult.endpoints, list);
            if (discoveredNewList.size() > 8) discoveredNewList = discoveredNewList.subList(0, 8);
            java.util.Set<String> discoveredNewSet = new java.util.LinkedHashSet<>(discoveredNewList);
            java.util.LinkedHashSet<String> extraCandidates = new java.util.LinkedHashSet<>(discoveredNewSet);
            if (bestCatalogJson != null && bestCatalogSource != null) {
                String preview = Androidnet.mergeRouteCatalog(bestCatalogJson, bestCatalogSource, pin, useEmbedded, !bestSourceManual);
                if (!preview.isEmpty()) {
                    try {
                        org.json.JSONArray arr = new JSONObject(preview).optJSONArray("endpoints");
                        if (arr != null) {
                            for (int i = 0; i < arr.length(); i++) {
                                String item = arr.optString(i, "");
                                if (!item.isEmpty() && !list.contains(item) && extraCandidates.size() < 16) extraCandidates.add(item);
                            }
                        }
                    } catch (Exception ignored) { }
                }
            }

            boolean discoveredVerified = false;
            if (!extraCandidates.isEmpty()) {
                final String round2Notice = !discoveredNewSet.isEmpty()
                    ? "发现局域网新地址，正在验证…"
                    : "已获取电脑新地址，正在验证…";
                main.post(() -> {
                    if (probeGen != probeGeneration || !selectedID.equals(savedComputers.selected)) return;
                    routeRefreshNotice = round2Notice;
                    routeRefreshNoticeWarning = false;
                    if (refreshRoutesDialog != null) refreshRoutesDialog.run();
                });
                java.util.List<String> extraList = new java.util.ArrayList<>(extraCandidates);
                String extraRaw = tailscale.probeRoutes(directory, new org.json.JSONArray(extraList).toString(), pin, credential, 8000);
                try {
                    org.json.JSONArray array = new org.json.JSONArray(extraRaw);
                    for (int i = 0; i < array.length(); i++) {
                        JSONObject row = array.getJSONObject(i);
                        String ep = row.getString("endpoint");
                        boolean ok = row.optBoolean("ok", false);
                        Long connectMs = row.has("connectMs") && !row.isNull("connectMs") ? row.getLong("connectMs") : null;
                        results.put(ep, new RouteProbeEntry(ok, row.optLong("latencyMs", 0), connectMs, row.optString("error", "")));
                        if (ok) {
                            if (discoveredNewSet.contains(ep)) discoveredVerified = true;
                            JSONObject catalog = row.optJSONObject("connectionRoutes");
                            if (catalog != null && (bestCatalogJson == null || discoveredNewSet.contains(ep))) {
                                bestCatalogJson = catalog.toString();
                                bestCatalogSource = ep;
                                bestSourceManual = false;
                            }
                        }
                    }
                } catch (Exception ignored) { }
            }

            boolean anyReachable = false;
            for (RouteProbeEntry entry : results.values()) {
                if (entry.ok) { anyReachable = true; break; }
            }

            JSONObject mergedCatalog = null;
            if (bestCatalogJson != null && bestCatalogSource != null) {
                String merged = Androidnet.mergeRouteCatalog(bestCatalogJson, bestCatalogSource, pin, useEmbedded, !bestSourceManual);
                if (!merged.isEmpty()) {
                    try { mergedCatalog = new JSONObject(merged); } catch (Exception ignored) { }
                }
            }
            final JSONObject finalCatalog = mergedCatalog;
            final String finalRawCatalog = bestCatalogJson;
            final boolean finalDiscoveredVerified = discoveredVerified;
            final boolean finalAnyReachable = anyReachable;
            final LanDiscovery.DiscoveryStatus finalDiscoveryStatus = discoveryResult.status;
            main.post(() -> {
                if (probeGen != probeGeneration || !selectedID.equals(savedComputers.selected)) return;
                probingRoutes = false;
                boolean catalogChanged = finalCatalog != null && applyProbedCatalog(finalCatalog, finalRawCatalog, credential, pin, useEmbedded);
                JSONObject latest = savedComputers.current();
                java.util.Set<String> keep = new java.util.HashSet<>();
                if (latest != null) keep.addAll(ConnectionStore.availableEndpoints(latest));
                if (preferredEndpoint != null) keep.add(preferredEndpoint);
                routeProbes.keySet().retainAll(keep);
                for (java.util.Map.Entry<String, RouteProbeEntry> entry : results.entrySet()) {
                    if (keep.contains(entry.getKey())) routeProbes.put(entry.getKey(), entry.getValue());
                }
                routeRefreshNoticeWarning = false;
                if (finalDiscoveredVerified && catalogChanged) {
                    routeRefreshNotice = "已在局域网发现电脑新地址并同步列表";
                } else if (finalDiscoveredVerified) {
                    routeRefreshNotice = "已在局域网发现并验证电脑地址";
                } else if (catalogChanged) {
                    routeRefreshNotice = "已从电脑同步最新地址列表";
                } else if (!finalAnyReachable) {
                    routeRefreshNoticeWarning = true;
                    routeRefreshNotice = finalDiscoveryStatus == LanDiscovery.DiscoveryStatus.NO_WIFI
                        ? "当前未连接 Wi-Fi，无法扫描局域网地址"
                        : "未探测到可用地址，请确认电脑上的 WeQ 在线且与手机在同一局域网，或手动添加地址。";
                } else {
                    routeRefreshNotice = null;
                }
                if (refreshRoutesDialog != null) refreshRoutesDialog.run();
            });
        });
    }
    private void selectRoutePreference(String target, boolean keepWeb) {
        selectRoutePreference(target, keepWeb, false);
    }
    private void selectRoutePreference(String target, boolean keepWeb, boolean resetPreviousOnFailure) {
        JSONObject current = savedComputers.current();
        if (current == null || pairingInProgress || switchingRoute) return;
        final boolean hadPinned = preferredEndpoint != null;
        if (target != null && !(Invitation.isDirectEndpoint(target) && ConnectionStore.hasFingerprint(current)) && !(Invitation.isTailnetEndpoint(target) && ConnectionStore.allowsEmbedded(current))) {
            routeSwitchError = "目标地址无效或当前配对不允许该连接方式。";
            if (refreshRoutesDialog != null) refreshRoutesDialog.run();
            return;
        }
        try {
            JSONObject updated = new JSONObject(current.toString());
            if (target == null) updated.remove("preferredEndpoint");
            else updated.put("preferredEndpoint", target);
            saveComputers(savedComputers.save(updated, false));
            preferredEndpoint = target;
            routeSwitchError = null;
            routeRefreshNotice = null;
            routeRefreshNoticeWarning = false;
            publishConnectionHealth();
        } catch (Exception e) {
            routeSwitchError = "无法保存连接方式偏好。";
            if (refreshRoutesDialog != null) refreshRoutesDialog.run();
            return;
        }
        if (!keepWeb || webGateway == null) {
            retryComputer();
            return;
        }
        final String credential = current.optString("token", "");
        final String pin = current.optString("fingerprint", "");
        final boolean useEmbedded = ConnectionStore.allowsEmbedded(current);
        final java.util.List<String> fullList = ConnectionStore.availableEndpoints(current);
        final java.util.List<String> manualList = ConnectionStore.manualEndpoints(current);
        final String manualJson = manualList.isEmpty() ? "" : new org.json.JSONArray(manualList).toString();
        final String candidateRoutes = target != null ? new org.json.JSONArray().put(target).toString() : new org.json.JSONArray(fullList).toString();
        final String targetEntry = target != null ? target : (fullList.isEmpty() ? current.optString("endpoint", "") : fullList.get(0));
        final boolean pinRoute = target != null;
        final String directory = networkDirectory != null ? networkDirectory : new java.io.File(getNoBackupFilesDir(), "tailnet").getAbsolutePath();
        final WebGateway gateway = webGateway;
        final int revision = generation;
        final Client previous = node;
        cancelRouteDiscovery();
        final LanDiscovery.CancelToken discoveryCancel = routeDiscoveryCancel;
        switchingRoute = true;
        if (refreshRoutesDialog != null) refreshRoutesDialog.run();
        worker.execute(() -> {
            Client candidate = null;
            try {
                if (pin.isEmpty() && (pinRoute || fullList.size() <= 1)) {
                    String base = new java.io.File(getNoBackupFilesDir(), "tailnet").getAbsolutePath();
                    String dir = networkDirectory != null ? networkDirectory : base;
                    candidate = tailscale.start(dir, testControl == null ? "" : testControl, "");
                    StatusWait wait = candidate.newStatusWait(45000);
                    JSONObject ts = new JSONObject(wait.result());
                    if (!"Running".equals(ts.optString("state"))) throw new Exception("内嵌网络未就绪");
                } else {
                    candidate = tailscale.newPendingMultiClient(directory, candidateRoutes, pin, credential);
                    if (pinRoute) candidate.pinRoute();
                    else if (!manualJson.isEmpty()) candidate.setManualEndpoints(manualJson, useEmbedded);
                    try {
                        candidate.connectRoutes();
                    } catch (Exception connectErr) {
                        if (pinRoute || !isNonFatalRouteError(connectErr) || !tryDiscoverAndSelect(candidate, pin, fullList, 8000, discoveryCancel)) {
                            throw connectErr;
                        }
                    }
                }
                long started = SystemClock.elapsedRealtime();
                String raw = candidate.request(targetEntry, "/v1/status", "GET", credential, "");
                JSONObject status = response(raw);
                long milliseconds = SystemClock.elapsedRealtime() - started;
                if (!"WeQ Remote".equals(status.getString("product")) || status.getInt("protocol") != 1 || !"status:read".equals(status.getString("scope")) || !status.getBoolean("online")) {
                    throw new Exception("电脑返回了不兼容的数据");
                }
                String webRelease = status.optString("webRelease", "");
                String themeAccent = ThemeAccent.fromStatus(status.opt("themeAccent"));
                JSONObject catalog = status.optJSONObject("connectionRoutes");
                String refreshedRoutes = candidate.refreshRoutes(targetEntry, credential, pin, catalog == null ? "" : catalog.toString(), useEmbedded);
                JSONObject updatedRoutes = refreshedRoutes.isEmpty() ? null : new JSONObject(refreshedRoutes);
                candidate.attachWebRelease(gateway, targetEntry, webRelease);
                String actual = candidate.activeEndpoint();
                if (actual == null || actual.isEmpty()) actual = targetEntry;
                boolean embedded = candidate.usesEmbeddedNetwork();
                final Client adopted = candidate;
                final String finalActual = actual;
                candidate = null;
                main.post(() -> {
                    switchingRoute = false;
                    if (revision != generation || webGateway != gateway) { closeClient(adopted); return; }
                    if (previous != null && previous != adopted) closeClient(previous);
                    node = adopted;
                    token = credential;
                    fingerprint = pin.isEmpty() ? null : pin;
                    allowsEmbedded = useEmbedded;
                    if (connectionRoutes == null) {
                        java.util.List<String> existingReported = ConnectionStore.reportedEndpoints(current);
                        if (!existingReported.isEmpty()) connectionRoutes = new org.json.JSONArray(existingReported).toString();
                    }
                    endpoint = targetEntry;
                    activeEndpoint = finalActual;
                    connectionRoute = Invitation.routeKind(finalActual);
                    networkState.setText(embedded ? "Tailscale：已连接" : "Tailscale：未使用（系统网络）");
                    online = true;
                    paired = true;
                    computerVerified = true;
                    routeSwitchError = null;
                    unversionedComputerWeb = webRelease.isEmpty();
                    receiveThemeAccent(themeAccent);
                    try { saveConnectionRoutes(updatedRoutes, credential); } catch (Exception ignored) { }
                    health.succeeded(System.currentTimeMillis(), milliseconds, SystemClock.elapsedRealtime());
                    publishConnectionHealth();
                    scheduleConnectionWarning();
                    render();
                    if (refreshRoutesDialog != null) refreshRoutesDialog.run();
                });
            } catch (Exception e) {
                if (candidate != null) closeClient(candidate);
                final String msg = e.getMessage();
                main.post(() -> {
                    switchingRoute = false;
                    if (revision != generation || webGateway != gateway) return;
                    if ((pinRoute || resetPreviousOnFailure || hadPinned) && previous != null) {
                        node = null;
                        activeEndpoint = null;
                        connectionRoute = "未选择";
                        closeClient(previous);
                    }
                    online = false;
                    computerVerified = false;
                    JSONObject latestComputer = savedComputers.current();
                    boolean missingPinned = target != null && latestComputer != null && !ConnectionStore.availableEndpoints(latestComputer).contains(target);
                    routeSwitchError = target != null
                        ? (missingPinned
                            ? "已固定的地址 " + target + " 已不在电脑当前地址列表中，可切回自动选路或选择其他地址。"
                            : "已固定连接 " + target + "，但当前无法访问。可切回自动选路或选择其他地址。")
                        : (msg == null || msg.isEmpty() ? "切换失败，请检查网络或地址状态。" : msg);
                    health.checkFailed(SystemClock.elapsedRealtime());
                    publishConnectionHealth();
                    scheduleConnectionWarning();
                    render();
                    if (refreshRoutesDialog != null) refreshRoutesDialog.run();
                });
            }
        });
    }
    private void showDetailsMenu() {
        if (!visible || isFinishing() || isDestroyed() || !getWindow().getDecorView().isAttachedToWindow()) return;
        dismissZoomOverlay(true);
        LinearLayout content = new LinearLayout(this);
        content.setOrientation(LinearLayout.VERTICAL);
        content.setPadding(dp(24), dp(12), dp(24), dp(8));
        android.widget.ScrollView scroll = new android.widget.ScrollView(this);
        scroll.addView(content);
        android.app.AlertDialog menu = new android.app.AlertDialog.Builder(this).setTitle("更多")
            .setView(scroll).setNegativeButton("完成", null).create();
        boolean insideWeb = webLoaded || webView != null && reconnectPaused;
        if (insideWeb) {
            LinearLayout computers = settingsGroup(content, "电脑", 0);
            for (JSONObject computer : savedComputers.computers) {
                String id = ConnectionStore.id(computer), label = ConnectionStore.label(computer);
                if (id.equals(savedComputers.selected)) {
                    TextView current = text(label + "（当前）", 16);
                    current.setGravity(android.view.Gravity.CENTER_VERTICAL);
                    current.setMinHeight(dp(48));
                    computers.addView(current);
                } else {
                    computers.addView(button(label, () -> { menu.dismiss(); switchComputer(id); }));
                }
            }
            computers.addView(button("添加电脑", () -> { menu.dismiss(); beginAddingComputer(); }));
        }
        LinearLayout connection = settingsGroup(content, "连接详情", insideWeb ? 16 : 0);
        boolean pinnedFailing = preferredEndpoint != null && !addingComputer
            && (health.suspected || routeSwitchError != null
                || (failure != null && failure.kind == FailureKind.CONNECTION)
                || (webGateway != null && !online));
        if (pinnedFailing) {
            TextView pinnedWarning = text("当前已固定地址（" + preferredEndpoint + "），连接失败时不会自动切换。可在「连接方式与地址」中切回自动选路或更换地址。", 13);
            pinnedWarning.setTextColor(Color.rgb(198, 40, 40));
            LinearLayout.LayoutParams warnParams = new LinearLayout.LayoutParams(-1, -2);
            warnParams.bottomMargin = dp(8);
            connection.addView(pinnedWarning, warnParams);
        }
        TextView details = text(connectionDetails(), 14);
        details.setTextIsSelectable(true);
        connection.addView(details, new LinearLayout.LayoutParams(-1, -2));
        if (loginURL != null) {
            connection.addView(button("打开 Tailscale 登录", () -> {
                menu.dismiss();
                openTailscaleLogin();
            }));
        }
        if (savedComputers.current() != null && !addingComputer) {
            connection.addView(button("连接方式与地址", () -> {
                menu.dismiss();
                showRoutesDialog();
            }));
        }
        if (paired && !hasWebFailure()) {
            connection.addView(button("立即检查", () -> {
                menu.dismiss();
                verify();
            }));
        }
        if (hasWebRecovery()) {
            connection.addView(button("重新连接", () -> {
                menu.dismiss();
                retryComputer();
            }));
            connection.addView(button("断开连接", () -> {
                menu.dismiss();
                reconnectPaused = true;
                disconnectNetwork();
                if (android.animation.ValueAnimator.areAnimatorsEnabled()) {
                    setupView.setAlpha(0);
                    setupView.animate().alpha(1).setDuration(180).start();
                }
            }));
        }
        android.widget.Switch autoConnect = new android.widget.Switch(this);
        autoConnect.setText("启动 App 时自动连接");
        autoConnect.setMinHeight(dp(48));
        autoConnect.setChecked(getPreferences(MODE_PRIVATE).getBoolean("autoConnectOnLaunch", true));
        autoConnect.setOnCheckedChangeListener((view, enabled) -> getPreferences(MODE_PRIVATE).edit().putBoolean("autoConnectOnLaunch", enabled).apply());
        connection.addView(autoConnect, new LinearLayout.LayoutParams(-1, -2));
        if (localCacheSettings != null) {
            localCacheSettings.addRows(settingsGroup(content, "本机缓存", 16));
        }
        addThemeSettings(settingsGroup(content, "主题色", 16), menu);
        addPageZoomSettings(settingsGroup(content, "界面缩放", 16), menu, insideWeb && webLoaded);
        LinearLayout updates = settingsGroup(content, "软件更新", 16);
        android.widget.Switch prerelease = new android.widget.Switch(this);
        prerelease.setText("检查测试版");
        prerelease.setMinHeight(dp(48));
        prerelease.setChecked(getPreferences(MODE_PRIVATE).getBoolean("checkPrerelease", false));
        prerelease.setEnabled(!checkingUpdates);
        prerelease.setOnCheckedChangeListener((view, enabled) -> getPreferences(MODE_PRIVATE).edit().putBoolean("checkPrerelease", enabled).apply());
        updates.addView(prerelease, new LinearLayout.LayoutParams(-1, -2));
        Button checkUpdate = button("检查更新", () -> {
            menu.dismiss();
            checkUpdates();
        });
        checkUpdate.setEnabled(!checkingUpdates);
        updates.addView(checkUpdate);
        menu.show();
    }

    private void renameComputer(String id) {
        JSONObject current = savedComputers.current();
        if (current == null || !id.equals(ConnectionStore.id(current))) return;
        EditText name = new EditText(this);
        name.setSingleLine(true);
        name.setFilters(new android.text.InputFilter[] { new android.text.InputFilter.LengthFilter(40) });
        name.setHint(ConnectionStore.address(current));
        name.setText(current.optString("name"));
        name.setSelection(name.length());
        LinearLayout content = new LinearLayout(this);
        content.setPadding(dp(24), dp(12), dp(24), 0);
        content.addView(name, new LinearLayout.LayoutParams(-1, -2));
        new android.app.AlertDialog.Builder(this).setTitle("重命名电脑").setView(content)
            .setNegativeButton("取消", null).setPositiveButton("保存", (dialog, which) -> {
                JSONObject latest = savedComputers.current();
                if (latest == null || !id.equals(ConnectionStore.id(latest))) return;
                try {
                    String text = name.getText().toString().trim();
                    JSONObject updated = new JSONObject(latest.toString()).put("name", text.isEmpty() ? null : text);
                    saveComputers(savedComputers.save(updated, false));
                    render();
                } catch (Exception e) {
                    new android.app.AlertDialog.Builder(this).setMessage("无法保存电脑名称").setPositiveButton("好", null).show();
                }
            }).show();
    }

    private String themeAccent() {
        return syncComputerThemeAccent && computerThemeAccent != null ? computerThemeAccent : localThemeAccent;
    }

    String webThemeAccent() { return webThemeAccent; }

    private void updateThemeAccent() {
        repaintHomeTheme.run();
        if (repaintThemeSettings != null) repaintThemeSettings.run();
        String next = syncComputerThemeAccent ? "" : localThemeAccent;
        if (!next.equals(webThemeAccent)) {
            webThemeAccent = next;
            if (webFeatures != null) webFeatures.themeAccentChanged();
        }
    }

    private void receiveThemeAccent(String value) {
        if (java.util.Objects.equals(computerThemeAccent, value)) return;
        computerThemeAccent = value;
        if (syncComputerThemeAccent) updateThemeAccent();
    }

    private void addThemeSettings(LinearLayout group, android.app.AlertDialog menu) {
        android.widget.Switch sync = new android.widget.Switch(this);
        sync.setText("同步电脑主题色");
        sync.setMinHeight(dp(48));
        sync.setChecked(syncComputerThemeAccent);
        final android.content.res.ColorStateList defaultThumb = sync.getThumbTintList();
        group.addView(sync, new LinearLayout.LayoutParams(-1, -2));
        android.widget.ImageButton[] buttons = new android.widget.ImageButton[ThemeAccent.PRESETS.length];
        LinearLayout row = null;
        for (int i = 0; i < buttons.length; i++) {
            if (i % 3 == 0) {
                row = new LinearLayout(this);
                group.addView(row, new LinearLayout.LayoutParams(-1, -2));
            }
            final int index = i;
            android.widget.ImageButton button = new android.widget.ImageButton(this);
            buttons[i] = button;
            button.setBackgroundResource(android.R.drawable.list_selector_background);
            button.setContentDescription(ThemeAccent.NAMES[i]);
            button.setScaleType(android.widget.ImageView.ScaleType.CENTER);
            button.setOnClickListener(view -> {
                localThemeAccent = ThemeAccent.PRESETS[index];
                getPreferences(MODE_PRIVATE).edit().putString("localThemeAccent", localThemeAccent).apply();
                updateThemeAccent();
            });
            row.addView(button, new LinearLayout.LayoutParams(0, dp(48), 1));
        }
        Runnable repaint = () -> {
            boolean following = syncComputerThemeAccent && computerThemeAccent != null;
            sync.setThumbTintList(syncComputerThemeAccent
                ? android.content.res.ColorStateList.valueOf(accentColor) : defaultThumb);
            String current = themeAccent().isEmpty() ? ThemeAccent.DEFAULT : themeAccent();
            for (int i = 0; i < buttons.length; i++) {
                boolean selected = ThemeAccent.PRESETS[i].equals(current);
                int fill = ThemeAccent.fill(ThemeAccent.PRESETS[i], false);
                GradientDrawable circle = oval(fill);
                circle.setSize(dp(28), dp(28));
                if (selected) {
                    android.graphics.drawable.Drawable check = getDrawable(android.R.drawable.checkbox_on_background).mutate();
                    check.setTint(ThemeAccent.onFill(fill));
                    android.graphics.drawable.LayerDrawable swatch = new android.graphics.drawable.LayerDrawable(new android.graphics.drawable.Drawable[]{circle, check});
                    swatch.setLayerSize(1, dp(16), dp(16));
                    swatch.setLayerGravity(1, android.view.Gravity.CENTER);
                    buttons[i].setImageDrawable(swatch);
                } else buttons[i].setImageDrawable(circle);
                buttons[i].setSelected(selected);
                buttons[i].setEnabled(!following);
                buttons[i].setAlpha(following && !selected ? 0.65f : 1);
            }
        };
        repaintThemeSettings = repaint;
        sync.setOnCheckedChangeListener((view, enabled) -> {
            syncComputerThemeAccent = enabled;
            getPreferences(MODE_PRIVATE).edit().putBoolean("syncComputerThemeAccent", enabled).apply();
            updateThemeAccent();
        });
        menu.setOnDismissListener(dialog -> { if (repaintThemeSettings == repaint) repaintThemeSettings = null; });
        repaint.run();
    }

    String webPageZoomViewport() {
        float density = Math.max(0.1f, displayDensity);
        int widthPx = lastWebWidthPx;
        return PageZoom.viewportContent(widthPx / density, pageZoomPercent, true);
    }

    private void setPageZoomPercent(int percent, boolean persist) {
        int clamped = PageZoom.clamp(percent);
        boolean changed = pageZoomPercent != clamped;
        pageZoomPercent = clamped;
        if (persist) {
            zoomHasUncommitted = false;
            getPreferences(MODE_PRIVATE).edit().putInt("pageZoomPercent", clamped).apply();
        } else if (changed) {
            zoomHasUncommitted = true;
        }
        if (changed) {
            if (webFeatures != null) webFeatures.applyPageZoom(webPageZoomViewport());
            if (webKeyboardManaged) {
                webKeyboardEpoch++;
                if (webShell != null) webShell.requestApplyInsets();
            }
        }
    }

    private void addPageZoomSettings(LinearLayout group, android.app.AlertDialog menu, boolean livePreview) {
        if (livePreview) {
            group.addView(button("调整缩放比例（" + PageZoom.label(pageZoomPercent) + "）", () -> {
                menu.dismiss();
                hideSoftKeyboard();
                showZoomOverlay();
            }));
            return;
        }
        LinearLayout header = new LinearLayout(this);
        header.setOrientation(LinearLayout.HORIZONTAL);
        header.setGravity(android.view.Gravity.CENTER_VERTICAL);
        TextView title = text("缩放比例", 15);
        TextView valueText = text(PageZoom.label(pageZoomPercent), 15);
        valueText.setTypeface(android.graphics.Typeface.MONOSPACE);
        header.addView(title, new LinearLayout.LayoutParams(0, -2, 1f));
        header.addView(valueText, new LinearLayout.LayoutParams(-2, -2));
        group.addView(header, new LinearLayout.LayoutParams(-1, -2));

        android.widget.SeekBar slider = new android.widget.SeekBar(this);
        slider.setMax(PageZoom.MAX_PERCENT - PageZoom.MIN_PERCENT);
        slider.setProgress(pageZoomPercent - PageZoom.MIN_PERCENT);
        slider.setContentDescription("界面缩放比例");
        slider.setProgressTintList(android.content.res.ColorStateList.valueOf(accentColor));
        slider.setThumbTintList(android.content.res.ColorStateList.valueOf(accentColor));
        LinearLayout.LayoutParams sliderParams = new LinearLayout.LayoutParams(-1, -2);
        sliderParams.topMargin = dp(8);
        group.addView(slider, sliderParams);

        Button reset = button("还原默认（100%）", () -> {
            slider.setProgress(PageZoom.DEFAULT_PERCENT - PageZoom.MIN_PERCENT);
            valueText.setText(PageZoom.label(PageZoom.DEFAULT_PERCENT));
            setPageZoomPercent(PageZoom.DEFAULT_PERCENT, true);
        });
        reset.setEnabled(pageZoomPercent != PageZoom.DEFAULT_PERCENT);
        group.addView(reset);

        slider.setOnSeekBarChangeListener(new android.widget.SeekBar.OnSeekBarChangeListener() {
            @Override public void onProgressChanged(android.widget.SeekBar seekBar, int progress, boolean fromUser) {
                int next = PageZoom.clamp(PageZoom.MIN_PERCENT + progress);
                valueText.setText(PageZoom.label(next));
                reset.setEnabled(next != PageZoom.DEFAULT_PERCENT);
            }
            @Override public void onStartTrackingTouch(android.widget.SeekBar seekBar) { }
            @Override public void onStopTrackingTouch(android.widget.SeekBar seekBar) {
                int next = PageZoom.clamp(PageZoom.MIN_PERCENT + seekBar.getProgress());
                setPageZoomPercent(next, true);
            }
        });
    }

    private void hideSoftKeyboard() {
        android.view.inputmethod.InputMethodManager imm =
            (android.view.inputmethod.InputMethodManager) getSystemService(INPUT_METHOD_SERVICE);
        View focus = getCurrentFocus();
        if (focus == null) focus = webView != null ? webView : surface;
        if (imm != null && focus != null) imm.hideSoftInputFromWindow(focus.getWindowToken(), 0);
    }

    private void scheduleThrottledZoom(int next) {
        long now = SystemClock.uptimeMillis();
        long elapsed = now - lastZoomApplyAt;
        if (elapsed >= 90L) {
            if (pendingZoomApply != null) { main.removeCallbacks(pendingZoomApply); pendingZoomApply = null; }
            lastZoomApplyAt = now;
            setPageZoomPercent(next, false);
            return;
        }
        long delay = Math.max(16L, 90L - elapsed);
        if (pendingZoomApply != null) main.removeCallbacks(pendingZoomApply);
        pendingZoomApply = () -> {
            pendingZoomApply = null;
            lastZoomApplyAt = SystemClock.uptimeMillis();
            setPageZoomPercent(zoomDraftPercent, false);
        };
        main.postDelayed(pendingZoomApply, delay);
    }

    private void showZoomOverlay() {
        if (surface == null || webView == null || !webLoaded || isFinishing() || isDestroyed()) return;
        dismissZoomOverlay(false);
        zoomDraftPercent = pageZoomPercent;
        lastZoomApplyAt = 0L;

        boolean dark = "dark".equals(webThemeMode)
            || (webThemeMode == null && (getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES);
        int cardBg = dark ? Color.argb(242, 32, 36, 38) : Color.argb(245, 255, 255, 255);
        int cardStroke = dark ? Color.argb(46, 255, 255, 255) : Color.argb(36, 0, 0, 0);
        int ink = dark ? Color.rgb(236, 240, 240) : Color.rgb(24, 30, 31);
        int muted = dark ? Color.rgb(166, 174, 176) : Color.rgb(104, 114, 116);
        int accentFill = ThemeAccent.fill(themeAccent(), dark);
        int readableAccent = ThemeAccent.readable(accentFill, dark);

        GradientDrawable cardDrawable = new GradientDrawable();
        cardDrawable.setColor(cardBg);
        cardDrawable.setCornerRadius(dp(16));
        cardDrawable.setStroke(Math.max(1, dp(1)), cardStroke);

        LinearLayout card = new LinearLayout(this);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setBackground(cardDrawable);
        card.setElevation(dp(8));
        card.setPadding(dp(16), dp(12), dp(16), dp(12));
        card.setClickable(true);

        LinearLayout topRow = new LinearLayout(this);
        topRow.setOrientation(LinearLayout.HORIZONTAL);
        topRow.setGravity(android.view.Gravity.CENTER_VERTICAL);
        TextView title = text("界面缩放", 15);
        title.setTypeface(null, android.graphics.Typeface.BOLD);
        title.setTextColor(ink);
        TextView valueText = text(PageZoom.label(zoomDraftPercent), 15);
        valueText.setTypeface(android.graphics.Typeface.MONOSPACE, android.graphics.Typeface.BOLD);
        valueText.setTextColor(readableAccent);
        LinearLayout.LayoutParams valParams = new LinearLayout.LayoutParams(-2, -2);
        valParams.leftMargin = dp(8);
        View spacer = new View(this);

        TextView resetBtn = text("还原", 14);
        resetBtn.setTextColor(zoomDraftPercent == PageZoom.DEFAULT_PERCENT ? muted : ink);
        resetBtn.setEnabled(zoomDraftPercent != PageZoom.DEFAULT_PERCENT);
        resetBtn.setPadding(dp(10), dp(6), dp(10), dp(6));
        resetBtn.setBackgroundResource(android.R.drawable.list_selector_background);

        TextView doneBtn = text("完成", 14);
        doneBtn.setTypeface(null, android.graphics.Typeface.BOLD);
        doneBtn.setTextColor(readableAccent);
        doneBtn.setPadding(dp(10), dp(6), dp(4), dp(6));
        doneBtn.setBackgroundResource(android.R.drawable.list_selector_background);

        topRow.addView(title, new LinearLayout.LayoutParams(-2, -2));
        topRow.addView(valueText, valParams);
        topRow.addView(spacer, new LinearLayout.LayoutParams(0, 1, 1f));
        topRow.addView(resetBtn, new LinearLayout.LayoutParams(-2, -2));
        topRow.addView(doneBtn, new LinearLayout.LayoutParams(-2, -2));
        card.addView(topRow, new LinearLayout.LayoutParams(-1, -2));

        LinearLayout sliderRow = new LinearLayout(this);
        sliderRow.setOrientation(LinearLayout.HORIZONTAL);
        sliderRow.setGravity(android.view.Gravity.CENTER_VERTICAL);
        LinearLayout.LayoutParams rowParams = new LinearLayout.LayoutParams(-1, -2);
        rowParams.topMargin = dp(8);
        TextView minLabel = text(PageZoom.MIN_PERCENT + "%", 12);
        minLabel.setTextColor(muted);
        TextView maxLabel = text(PageZoom.MAX_PERCENT + "%", 12);
        maxLabel.setTextColor(muted);
        android.widget.SeekBar slider = new android.widget.SeekBar(this);
        slider.setMax(PageZoom.MAX_PERCENT - PageZoom.MIN_PERCENT);
        slider.setProgress(zoomDraftPercent - PageZoom.MIN_PERCENT);
        slider.setContentDescription("界面缩放比例");
        slider.setProgressTintList(android.content.res.ColorStateList.valueOf(accentFill));
        slider.setThumbTintList(android.content.res.ColorStateList.valueOf(accentFill));
        sliderRow.addView(minLabel, new LinearLayout.LayoutParams(-2, -2));
        LinearLayout.LayoutParams seekParams = new LinearLayout.LayoutParams(0, -2, 1f);
        seekParams.leftMargin = dp(6);
        seekParams.rightMargin = dp(6);
        sliderRow.addView(slider, seekParams);
        sliderRow.addView(maxLabel, new LinearLayout.LayoutParams(-2, -2));
        card.addView(sliderRow, rowParams);

        resetBtn.setOnClickListener(v -> {
            zoomDraftPercent = PageZoom.DEFAULT_PERCENT;
            slider.setProgress(PageZoom.DEFAULT_PERCENT - PageZoom.MIN_PERCENT);
            valueText.setText(PageZoom.label(PageZoom.DEFAULT_PERCENT));
            resetBtn.setEnabled(false);
            resetBtn.setTextColor(muted);
            if (pendingZoomApply != null) { main.removeCallbacks(pendingZoomApply); pendingZoomApply = null; }
            lastZoomApplyAt = SystemClock.uptimeMillis();
            setPageZoomPercent(PageZoom.DEFAULT_PERCENT, true);
        });
        doneBtn.setOnClickListener(v -> dismissZoomOverlay(true));
        slider.setOnSeekBarChangeListener(new android.widget.SeekBar.OnSeekBarChangeListener() {
            @Override public void onProgressChanged(android.widget.SeekBar seekBar, int progress, boolean fromUser) {
                int next = PageZoom.clamp(PageZoom.MIN_PERCENT + progress);
                zoomDraftPercent = next;
                valueText.setText(PageZoom.label(next));
                boolean isDefault = next == PageZoom.DEFAULT_PERCENT;
                resetBtn.setEnabled(!isDefault);
                resetBtn.setTextColor(isDefault ? muted : ink);
                if (fromUser) scheduleThrottledZoom(next);
            }
            @Override public void onStartTrackingTouch(android.widget.SeekBar seekBar) { }
            @Override public void onStopTrackingTouch(android.widget.SeekBar seekBar) {
                if (pendingZoomApply != null) { main.removeCallbacks(pendingZoomApply); pendingZoomApply = null; }
                lastZoomApplyAt = SystemClock.uptimeMillis();
                setPageZoomPercent(zoomDraftPercent, true);
            }
        });

        int maxWidth = Math.min(Math.max(dp(260), getResources().getDisplayMetrics().widthPixels - dp(32)), dp(420));
        android.widget.FrameLayout.LayoutParams overlayParams =
            new android.widget.FrameLayout.LayoutParams(maxWidth, -2, android.view.Gravity.BOTTOM | android.view.Gravity.CENTER_HORIZONTAL);
        overlayParams.leftMargin = dp(16);
        overlayParams.rightMargin = dp(16);
        overlayParams.bottomMargin = dp(12);
        card.setOnApplyWindowInsetsListener((view, insets) -> {
            if (view.getLayoutParams() instanceof android.widget.FrameLayout.LayoutParams) {
                android.graphics.Rect bars = WindowInsetsHelper.contentInsets(insets);
                android.widget.FrameLayout.LayoutParams lp = (android.widget.FrameLayout.LayoutParams) view.getLayoutParams();
                int nextBottom = bars.bottom + dp(12);
                if (lp.bottomMargin != nextBottom) {
                    lp.bottomMargin = nextBottom;
                    view.setLayoutParams(lp);
                }
            }
            return insets;
        });

        zoomOverlay = card;
        surface.addView(card, overlayParams);
        card.requestApplyInsets();
    }

    private void dismissZoomOverlay(boolean commit) {
        boolean hadPending = pendingZoomApply != null;
        if (pendingZoomApply != null) {
            main.removeCallbacks(pendingZoomApply);
            pendingZoomApply = null;
        }
        if (commit && (hadPending || zoomHasUncommitted)) {
            setPageZoomPercent(zoomDraftPercent, true);
        } else if (!commit) {
            zoomHasUncommitted = false;
        }
        if (zoomOverlay != null) {
            if (surface != null) surface.removeView(zoomOverlay);
            zoomOverlay = null;
        }
    }

    private LinearLayout settingsGroup(LinearLayout content, String title, int topSpace) {
        LinearLayout group = new LinearLayout(this);
        group.setOrientation(LinearLayout.VERTICAL);
        group.setPadding(0, dp(topSpace), 0, 0);
        TextView heading = text(title, 14);
        heading.setTypeface(null, android.graphics.Typeface.BOLD);
        heading.setPadding(0, 0, 0, dp(4));
        if (android.os.Build.VERSION.SDK_INT >= 28) heading.setAccessibilityHeading(true);
        group.addView(heading);
        content.addView(group, new LinearLayout.LayoutParams(-1, -2));
        return group;
    }

    private void checkUpdates() {
        if (checkingUpdates || !visible || isFinishing() || isDestroyed()) return;
        checkingUpdates = true;
        final boolean includePrerelease = getPreferences(MODE_PRIVATE).getBoolean("checkPrerelease", false);
        android.app.AlertDialog progressDialog = new android.app.AlertDialog.Builder(this)
            .setTitle("检查更新").setMessage("正在检查更新…").setNegativeButton("关闭", null).show();
        worker.execute(() -> {
            String message;
            java.util.List<UpdateMirrors.Candidate> downloads = java.util.Collections.emptyList();
            try {
                ReleaseVersion current = ReleaseVersion.parse(appVersion);
                if (current == null) throw new Exception();
                org.json.JSONArray sources;
                try (java.io.InputStream stream = getAssets().open("update-mirrors.json")) {
                    java.io.ByteArrayOutputStream data = new java.io.ByteArrayOutputStream();
                    byte[] buffer = new byte[1024]; int count;
                    while ((count = stream.read(buffer)) != -1) data.write(buffer, 0, count);
                    sources = new org.json.JSONArray(data.toString("UTF-8"));
                }
                java.util.List<String> prefixes = new java.util.ArrayList<>();
                for (int i = 0; i < sources.length(); i++) prefixes.add(sources.getString(i));
                main.post(() -> { if (progressDialog.isShowing()) progressDialog.setMessage("正在读取发布版本…"); });
                org.json.JSONArray releases = new org.json.JSONArray(UpdateMirrors.releaseJSON());
                java.util.List<ReleaseCatalog.Entry> entries = new java.util.ArrayList<>();
                for (int i = 0; i < releases.length(); i++) {
                    JSONObject release = releases.getJSONObject(i);
                    org.json.JSONArray assets = release.getJSONArray("assets");
                    boolean hasManifest = false;
                    for (int j = 0; j < assets.length(); j++) if ("SHA256SUMS".equals(assets.getJSONObject(j).getString("name"))) hasManifest = true;
                    entries.add(new ReleaseCatalog.Entry(release.getString("tag_name"), release.getBoolean("draft"), release.getBoolean("prerelease"), !release.isNull("published_at"), hasManifest));
                }
                ReleaseCatalog release = ReleaseCatalog.select(entries, includePrerelease);
                boolean sampled = !dataSaverEnabled();
                main.post(() -> { if (progressDialog.isShowing()) progressDialog.setMessage(sampled ? "测速中（" + prefixes.size() + " 个源）" : "正在检查下载源（" + prefixes.size() + " 个）"); });
                java.util.List<UpdateMirrors.Candidate> ranked = UpdateMirrors.resolve(prefixes, release, sampled);
                UpdateMirrors.Candidate best = ranked.get(0);
                ReleaseVersion latest = best.manifest.version;
                int order = latest.compareTo(current);
                if (order > 0) downloads = ranked;
                String releaseURL = "https://github.com/DevvveQ/WeQ-Remote/releases/tag/v" + latest.text;
                message = (order > 0 ? "发现新版本 v" + latest.text + "\n当前 v" + appVersion + " → v" + latest.text : order == 0 ? "已是最新版本\n当前 v" + appVersion : "当前 v" + appVersion + "，最新发布为 v" + latest.text)
                    + "\n已自动选择加速站 " + best.label() + (sampled ? "（已测速）" : "（省流量，未下载测速）");
                final String finalReleaseURL = releaseURL;
                final String resultText = message;
                final java.util.List<UpdateMirrors.Candidate> availableDownloads = downloads;
                main.post(() -> {
                    checkingUpdates = false;
                    if (isFinishing() || isDestroyed()) return;
                    progressDialog.dismiss();
                    if (!visible) return;
                    LinearLayout body = new LinearLayout(this);
                    body.setOrientation(LinearLayout.VERTICAL);
                    body.setPadding(dp(24), dp(12), dp(24), dp(4));
                    TextView msg = text(resultText, 14);
                    msg.setTextIsSelectable(true);
                    body.addView(msg, new LinearLayout.LayoutParams(-1, -2));
                    body.addView(button("查看发布说明", () -> {
                        try { startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse(finalReleaseURL)).addCategory(Intent.CATEGORY_BROWSABLE)); }
                        catch (android.content.ActivityNotFoundException missing) { android.widget.Toast.makeText(this, "未找到可用浏览器", android.widget.Toast.LENGTH_LONG).show(); }
                    }));
                    android.app.AlertDialog.Builder dialog = new android.app.AlertDialog.Builder(this).setTitle("检查更新").setView(body).setNegativeButton("完成", null);
                    if (!availableDownloads.isEmpty()) dialog.setPositiveButton("下载更新", (view, which) -> openUpdateDownload(availableDownloads.get(0)));
                    if (availableDownloads.size() > 1) dialog.setNeutralButton("备用下载", (view, which) -> {
                        String[] labels = availableDownloads.stream().map(UpdateMirrors.Candidate::label).toArray(String[]::new);
                        new android.app.AlertDialog.Builder(this).setTitle("下载源").setItems(labels, (choice, index) -> openUpdateDownload(availableDownloads.get(index))).setNegativeButton("取消", null).show();
                    });
                    dialog.show();
                });
                return;
            } catch (Exception failure) {
                message = "检查更新失败，无法读取发布版本或连接加速站，请检查网络后重试。";
            }
            final String result = message;
            main.post(() -> {
                checkingUpdates = false;
                if (isFinishing() || isDestroyed()) return;
                progressDialog.dismiss();
                if (!visible) return;
                new android.app.AlertDialog.Builder(this).setTitle("检查更新").setMessage(result).setNegativeButton("完成", null).show();
            });
        });
    }
    private void openUpdateDownload(UpdateMirrors.Candidate candidate) {
        try { startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse(candidate.downloadURL()))); }
        catch (android.content.ActivityNotFoundException missing) { android.widget.Toast.makeText(this, "未找到可用浏览器", android.widget.Toast.LENGTH_LONG).show(); }
    }

    void reloadWebRelease(android.webkit.WebView page) {
        if (webView != page || !webLoaded || webGateway == null || reloadingWebRelease || !visible) return;
        final WebGateway gateway = webGateway;
        final int revision = generation;
        final String targetURL = webStartupURL;
        reloadingWebRelease = true;
        worker.execute(() -> {
            boolean ok = false;
            try { ok = gateway.reload(); } catch (Exception ignored) { }
            final boolean ready = ok;
            main.post(() -> {
                if (webView != page) return;
                reloadingWebRelease = false;
                if (revision != generation || webGateway != gateway || !visible) return;
                if (ready) reloadWebView(targetURL);
                else if (webFeatures != null) webFeatures.reloadReleaseFailed();
            });
        });
    }

    private void reloadWebView() {
        reloadWebView(null);
    }

    private void reloadWebView(String targetURL) {
        main.removeCallbacks(restoreLoadingOverlay);
        setupOverlayDelayed = false;
        webLoaded = false;
        webMenuReady = false;
        webKeyboardManaged = false;
        webStartupRevision++;
        webStartupProblem = null;
        webDownload = null;
        webDevelopmentProgress = null;
        webLoadingStage = WebDownloadProgress.LOADING_MESSAGE;
        failure = null;
        showSetup();
        render();
        startWebStartupTimeout();
        if (targetURL != null) webView.loadUrl(targetURL);
        else webView.reload();
    }

    private void startNetwork() {
        startNetwork(null);
    }
    private void startNetwork(String authKey) {
        if (busy || node != null || !visible) return;
        busy = true; failure = null; networkState.setText("Tailscale：正在连接"); render();
        final int revision = generation;
        worker.execute(() -> {
            try {
                Future<?> pendingClose = closing;
                if (pendingClose != null) pendingClose.get();
                go.Seq.setContext(getApplicationContext());
                Androidnet.setInterfaces(interfaceSnapshot());
                if (revision != generation) return;
                String base = new java.io.File(getNoBackupFilesDir(), testControl == null ? "tailnet" : "tailnet-integration").getAbsolutePath();
                String directory = authKey != null ? Androidnet.authStateDir(base, authKey) : networkDirectory != null ? networkDirectory : base;
                Client client = tailscale.start(directory, testControl == null ? "" : testControl, authKey == null ? "" : authKey);
                main.post(() -> {
                    if (revision != generation || (!visible && !pairingInProgress) || hasWebFailure()) { closeClient(client); return; }
                    node = client; pendingNetworkDirectory = directory; refreshNetwork();
                });
            } catch (Exception e) { main.post(() -> { if (revision == generation) {
                enrolling = null; busy = false; enabled = false; networkState.setText("Tailscale：未启动");
                fail(revision, "无法启动 Tailscale，请重试。", FailureKind.CONNECTION);
            } }); }
        });
    }
    private void refreshNetwork() {
        final Client client = node; final int revision = generation;
        if (client == null || !visible || awaitingNetwork != null) return;
        long timeout = 45000;
        if (enrolling != null) {
            timeout = enrollmentDeadline - SystemClock.elapsedRealtime();
            if (enrolling.authKey != null) {
                long remaining = Math.max(15000L, enrolling.expiresAt - System.currentTimeMillis());
                timeout = Math.min(timeout, remaining);
            }
        }
        StatusWait readiness = client.newStatusWait(Math.max(1, timeout));
        awaitingNetwork = readiness;
        worker.execute(() -> {
            try {
                JSONObject status = new JSONObject(readiness.result());
                String state = status.getString("state"); String auth = status.optString("loginURL");
                main.post(() -> {
                    if (revision != generation || hasWebFailure()) return;
                    awaitingNetwork = null; busy = false;
                    online = "Running".equals(state); loginURL = safeLogin(auth);
                    networkState.setText("Tailscale：" + (online ? "已连接" : "NeedsMachineAuth".equals(state) ? "等待网络管理员批准" : loginURL != null ? "等待网络登录" : "正在连接"));
                    if (online) connectionRoute = "内嵌 Tailscale";
                    if (restoring && online) { busy = false; verify(); return; }
                    if (restoring && !online) {
                        fail(revision, "Tailscale 入网授权需更新，请在电脑生成包含 Key 的配对码，再扫码更新连接。", FailureKind.CONNECTION);
                        return;
                    }
                    if (enrolling != null) {
                        if (online) {
                            Invitation link = enrolling; enrolling = null;
                            Runnable resume = enrollmentAction; enrollmentAction = null;
                            networkDirectory = pendingNetworkDirectory;
                            busy = false;
                            if (resume != null) resume.run(); else claim(link);
                            return;
                        }
                        if (SystemClock.elapsedRealtime() >= enrollmentDeadline || enrolling.authKey != null && System.currentTimeMillis() >= enrolling.expiresAt || loginURL != null || "NeedsMachineAuth".equals(state)) {
                            stopNetwork(true); useSavedNetwork(); showFailure(rememberedComputer && !addingComputer ? FailureKind.CONNECTION : FailureKind.PAIRING,
                                "入网未完成，请检查 Key 是否已使用、过期或需要管理员批准，再重新生成邀请。"); return;
                        }
                        busy = true;
                    }
                    render();
                });
            } catch (Exception e) { main.post(() -> {
                if (revision != generation) return;
                awaitingNetwork = null;
                fail(revision, enrolling == null ? "网络状态读取失败，请重新连接" : "入网未完成，请检查 Key 或管理员批准后重试。",
                    enrolling == null ? FailureKind.CONNECTION : FailureKind.PAIRING);
            }); }
        });
    }
    private String safeLogin(String value) {
        try { URI url = new URI(value); return "https".equals(url.getScheme()) && "login.tailscale.com".equals(url.getHost()) && url.getUserInfo() == null && (url.getPort() == -1 || url.getPort() == 443) ? value : null; }
        catch (Exception e) { return null; }
    }
    private String interfaceSnapshot() throws Exception {
        org.json.JSONArray result = new org.json.JSONArray();
        java.util.Enumeration<java.net.NetworkInterface> values = java.net.NetworkInterface.getNetworkInterfaces();
        while (values != null && values.hasMoreElements()) {
            java.net.NetworkInterface value = values.nextElement();
            int flags = (value.isUp() ? 1 : 0) | (value.isLoopback() ? 4 : 2) | (value.isPointToPoint() ? 8 : 0) | (value.supportsMulticast() ? 16 : 0);
            org.json.JSONArray addresses = new org.json.JSONArray();
            for (java.net.InterfaceAddress address : value.getInterfaceAddresses()) {
                addresses.put(address.getAddress().getHostAddress().split("%")[0] + "/" + address.getNetworkPrefixLength());
            }
            result.put(new JSONObject().put("name", value.getName()).put("index", value.getIndex()).put("mtu", value.getMTU()).put("flags", flags).put("addresses", addresses));
        }
        return result.toString();
    }
    private void stopNetwork(boolean disable) {
        photoDecodeGeneration++; decodingPhoto = false;
        generation++; if (disable) enabled = false;
        enrolling = null; enrollmentAction = null; invitation.setText("");
        main.removeCallbacks(approvalPoll); main.removeCallbacks(reconnectPoll);
        if (awaitingNetwork != null) awaitingNetwork.close();
        awaitingNetwork = null; pendingNetworkDirectory = null;
        Client previous = node; node = null; online = false; loginURL = null; busy = false;
        clearComputer(); networkState.setText(enabled ? "Tailscale：已暂停" : "Tailscale：未启动"); render();
        if (previous != null) closeClient(previous);
    }
    private void disconnectNetwork() {
        stopNetwork(true);
        closing = closer.submit(tailscale::close);
    }
    private void closeClient(Client client) {
        Runnable release = () -> tailscale.release(client);
        try { closing = closer.submit(release); }
        catch (java.util.concurrent.RejectedExecutionException stopped) { Thread cleanup = new Thread(release, "weq-network-close"); cleanup.setDaemon(true); cleanup.start(); }
    }
    private void clearComputer() {
        healthEpoch++; connectionRecovery = 0;
        main.removeCallbacks(eventCheck); eventCheckPending = false; lastEventCheck = -5000;
        health = new ConnectionHealth(); connectionRoute = "未选择";
        receiveThemeAccent(null);
        dataSaverMode = "auto";
        closeWeb();
        generation++;
        probeGeneration++;
        cancelRouteDiscovery();
        cancelProbeDiscovery();
        pairingInProgress = false; approvalInFlight = false;
        main.removeCallbacks(approvalPoll); endpoint = null; activeEndpoint = null; routeSwitchError = null; routeRefreshNotice = null; routeRefreshNoticeWarning = false; switchingRoute = false; probingRoutes = false; lanDiscovering = false; routeProbes.clear(); probingEndpoints.clear(); unversionedComputerWeb = false; token = null; fingerprint = null; connectionRoutes = null; allowsEmbedded = false; claimID = null; paired = false; restoring = false; updatingConnection = false;
        computerVerified = false; failure = null; busy = false;
    }
    private void pair() {
        pair(false);
    }
    private void pair(boolean updating) {
        if (pairingInProgress) return;
        try {
            if (!ensureCredentialsLoaded(!updating)) { showFailure(FailureKind.VERIFICATION, "无法读取已保存的电脑凭据。"); return; }
            Invitation link = Invitation.parse(invitation.getText().toString());
            JSONObject match = updating ? savedComputers.current() : savedComputers.matching(link);
            if (match != null) {
                String id = ConnectionStore.id(match);
                if (!id.equals(savedComputers.selected)) selectComputer(id);
                else { addingComputer = false; stopNetwork(true); useSavedNetwork(); }
                reconnectPaused = false;
                updateConnection(link);
                return;
            }
            if (updating) return;
            if (rememberedComputer) {
                addingComputer = true;
                stopNetwork(true);
                useSavedNetwork();
            } else if (busy && testControl != null) return;
            reconnectPaused = false;
            if (link.multiRoute) {
                if (link.authKey != null && testControl != null) throw new Exception("测试网络不接受正式入网密钥");
                Runnable connect = () -> startMulti(new org.json.JSONArray(link.endpoints).toString(), link.fingerprint,
                    "", link.endpoints.stream().anyMatch(address -> address.startsWith("http://")), () -> claim(link));
                if (link.authKey == null) connect.run();
                else {
                    stopNetwork(true); pairingInProgress = true; enabled = true; enrolling = link;
                    enrollmentAction = connect; enrollmentDeadline = SystemClock.elapsedRealtime() + 45000;
                    startNetwork(link.authKey);
                }
                return;
            }
            if (link.fingerprint != null) { startDirect(link.endpoint, link.fingerprint, true, () -> claim(link)); return; }
            if (link.authKey != null || node == null || !online) {
                if (testControl != null) throw new Exception("测试网络不接受正式入网密钥");
                if (!visible) return;
                stopNetwork(true); pairingInProgress = true; enabled = true; enrolling = link; enrollmentDeadline = SystemClock.elapsedRealtime() + 45000;
                startNetwork(link.authKey);
                return;
            }
            claim(link);
        } catch (Exception e) { showFailure(updating ? FailureKind.VERIFICATION : FailureKind.PAIRING,
            "配对链接无效或已过期，请重新生成。旧版邀请需先连接电脑所在网络。"); }
    }
    private void beginRoute() {
        if (webGateway == null || !restoring) { stopNetwork(true); return; }
        Client previous = node;
        node = null;
        if (previous != null) closeClient(previous);
        generation++;
        cancelRouteDiscovery();
    }

    private void startDirect(String address, String pin, boolean pairing, Runnable next) {
        beginRoute(); pairingInProgress = pairing; busy = true; final int revision = generation; render();
        worker.execute(() -> {
            try {
                Client client = Androidnet.newDirectClient(address, pin);
                main.post(() -> {
                    if (revision != generation || hasWebFailure() || !canUseRoute()) { closeClient(client); return; }
                    node = client; fingerprint = pin; activeEndpoint = address; online = true; busy = false; connectionRoute = Invitation.routeKind(address); next.run();
                });
            } catch (Exception e) { fail(revision, "无法创建连接，请重试。", FailureKind.CONNECTION); }
        });
    }
    private void startMulti(String routes, String pin, String token, boolean useEmbedded, Runnable next) {
        startMulti(routes, pin, token, useEmbedded, false, "", next);
    }
    private void startMulti(String routes, String pin, String token, boolean useEmbedded, boolean pinRoute, String manualRoutes, Runnable next) {
        beginRoute(); pairingInProgress = token.isEmpty(); busy = true; final int revision = generation; final LanDiscovery.CancelToken discoveryCancel = routeDiscoveryCancel; render();
        worker.execute(() -> {
            try {
                Future<?> pendingClose = closing;
                if (pendingClose != null) pendingClose.get();
                go.Seq.setContext(getApplicationContext());
                Androidnet.setInterfaces(interfaceSnapshot());
                String base = new java.io.File(getNoBackupFilesDir(), "tailnet").getAbsolutePath();
                String directory = networkDirectory != null ? networkDirectory : base;
                if (revision != generation) return;
                Client client = tailscale.newPendingMultiClient(directory, routes, pin, token);
                if (pinRoute) client.pinRoute();
                else if (manualRoutes != null && !manualRoutes.isEmpty()) client.setManualEndpoints(manualRoutes, useEmbedded);
                main.post(() -> {
                    if (revision != generation || hasWebFailure() || !canUseRoute()) { closeClient(client); return; }
                    node = client;
                    worker.execute(() -> {
                        try {
                            try {
                                client.connectRoutes();
                            } catch (Exception connectErr) {
                                boolean canDiscover = !pinRoute && !token.isEmpty() && pin != null && !pin.isEmpty()
                                    && isNonFatalRouteError(connectErr) && revision == generation && canUseRoute() && !hasWebFailure();
                                java.util.List<String> tried = new java.util.ArrayList<>();
                                try {
                                    org.json.JSONArray arr = new org.json.JSONArray(routes);
                                    for (int i = 0; i < arr.length(); i++) tried.add(arr.optString(i, ""));
                                } catch (Exception ignored) { }
                                if (!canDiscover || !tryDiscoverAndSelect(client, pin, tried, 8000, discoveryCancel)) {
                                    throw connectErr;
                                }
                            }
                            boolean embedded = client.usesEmbeddedNetwork();
                            String actual = client.activeEndpoint();
                            main.post(() -> {
                                if (revision != generation || hasWebFailure() || !canUseRoute()) return;
                                if (embedded) networkDirectory = directory;
                                activeEndpoint = actual == null || actual.isEmpty() ? null : actual;
                                connectionRoute = activeEndpoint != null ? Invitation.routeKind(activeEndpoint) : (embedded ? "内嵌 Tailscale" : "系统网络（HTTPS）");
                                networkState.setText(embedded ? "Tailscale：已连接" : "Tailscale：未使用（系统网络）");
                                fingerprint = pin; allowsEmbedded = useEmbedded; online = true; busy = false; next.run();
                            });
                        } catch (Exception e) { failRoute(revision, e); }
                    });
                });
            } catch (Exception e) { failRoute(revision, e); }
        });
    }
    private boolean canUseRoute() { return visible || webGateway != null || pairingInProgress; }
    private void updateConnection(Invitation link) throws Exception {
        JSONObject saved = savedComputers.current();
        if (saved == null) throw new Exception("无法读取保存的电脑凭据");
        final String credential = saved.getString("token");
        if (!credential.matches("[a-f0-9]{64}")) throw new Exception("电脑凭据无效");
        Runnable resume = () -> {
            endpoint = link.endpoint; token = credential; paired = true; restoring = true;
            allowsEmbedded = link.endpoints.stream().anyMatch(address -> address.startsWith("http://"));
            updatingConnection = true; verify();
        };
        Runnable connect = () -> {
            if (link.multiRoute) startMulti(new org.json.JSONArray(link.endpoints).toString(), link.fingerprint, credential,
                link.endpoints.stream().anyMatch(address -> address.startsWith("http://")), false, "", () -> {
                    connectionRoutes = new org.json.JSONArray(link.endpoints).toString();
                    resume.run();
                });
            else if (link.fingerprint != null) {
                String singleRoute = new org.json.JSONArray().put(link.endpoint).toString();
                startMulti(singleRoute, link.fingerprint, credential, false, false, "", () -> {
                    connectionRoutes = singleRoute;
                    resume.run();
                });
            }
            else resume.run();
            updatingConnection = true;
        };
        if (link.authKey != null) {
            if (testControl != null) throw new Exception("测试网络不接受正式入网密钥");
            // 显式更新 Key 时先完成入网，不因局域网先响应而丢掉新 Key。
            stopNetwork(true); enabled = true;
            enrolling = link; enrollmentAction = connect; enrollmentDeadline = SystemClock.elapsedRealtime() + 45000;
            startNetwork(link.authKey);
        } else if (link.multiRoute || link.fingerprint != null) connect.run();
        else {
            stopNetwork(true); enabled = true;
            endpoint = link.endpoint; token = credential; paired = true; restoring = true; allowsEmbedded = true;
            startNetwork();
        }
        updatingConnection = true;
    }
    private void failRoute(int revision, Exception e) {
        // 选路探测已包含鉴权状态读取，撤销授权要在建连阶段直接清凭据，而不是当成普通网络失败。
        final String message = e == null ? null : e.getMessage();
        main.post(() -> {
            if (revision != generation) return;
            if (message != null && message.contains("设备未授权")) fail(revision, AUTHORIZATION_REJECTED);
            else if (message != null && message.contains("certificate changed"))
                fail(revision, "电脑证书已变化。请核对电脑后扫码更新连接。", FailureKind.VERIFICATION);
            else if (preferredEndpoint != null) {
                JSONObject current = savedComputers.current();
                boolean missing = current != null && !ConnectionStore.availableEndpoints(current).contains(preferredEndpoint);
                String detail = missing
                    ? "已固定的地址 " + preferredEndpoint + " 已不在电脑当前地址列表中，可切回自动选路或选择其他地址。"
                    : "已固定连接 " + preferredEndpoint + "，但当前无法访问。可切回自动选路或选择其他地址。";
                fail(revision, detail, FailureKind.CONNECTION);
            } else {
                fail(revision, "请确认电脑上的 WeQ 正在运行，且手机能访问电脑。", FailureKind.CONNECTION);
            }
        });
    }
    private String webCodeDirectory() { return new java.io.File(getCacheDir(), "web-code").getAbsolutePath(); }

    private void updateCachedWebAvailability() {
        hasCachedWeb = false;
        JSONObject saved = savedComputers.current();
        if (saved != null) hasCachedWeb = Androidnet.hasCachedWebRelease(webCodeDirectory(), ConnectionStore.id(saved));
    }

    private void openCachedWeb() {
        if (!hasCachedWeb || isConnecting()) return;
        reconnectPaused = true;
        stopNetwork(true);
        try {
            JSONObject saved = savedComputers.current();
            if (saved == null) throw new Exception("missing computer");
            String localSecret = Invitation.credential();
            webGateway = Androidnet.newWebGateway(saved.getString("token"), localSecret);
            webGateway.setBootstrapScript(webBootstrapScript());
            if (!webGateway.hasRelease()) throw new Exception("missing cache");
            showWeb(webGateway.origin(), localSecret, generation, false, "/");
        } catch (Exception e) {
            closeWeb();
            showFailure(FailureKind.WEB_LOAD, "无法打开本机缓存界面。");
        }
    }

    private boolean restoreComputer() {
        if (reconnectPaused || addingComputer || busy || hasWebFailure() || testControl != null || invitation.length() > 0) return false;
        try {
            if (!ensureCredentialsLoaded(false)) throw new Exception("无法读取已保存的电脑凭据。");
            JSONObject saved = savedComputers.current();
            if (saved == null) {
                showSetup(); render();
                return false;
            }
            rememberedComputer = true;
            useSavedNetwork();
            failure = null;
            computerVerified = false;
            String address = saved.getString("endpoint"), credential = saved.getString("token"), pin = saved.optString("fingerprint", "");
            if (!credential.matches("[a-f0-9]{64}")) throw new Exception("电脑凭据无效");
            restoring = true;
            org.json.JSONArray routes = saved.optJSONArray("endpoints");
            if (routes != null) {
                if (routes.length() == 0 || !address.equals(routes.getString(0))) throw new Exception("电脑地址无效");
            }
            java.util.List<String> available = ConnectionStore.availableEndpoints(saved);
            java.util.List<String> manual = ConnectionStore.manualEndpoints(saved);
            final String pinned = ConnectionStore.validPreferredEndpoint(saved);
            preferredEndpoint = pinned;
            if (routes == null && pin.isEmpty() && available.size() <= 1 && pinned == null) {
                endpoint = address; token = credential; paired = true; restoring = true; allowsEmbedded = true; enabled = true;
                startNetwork();
                return true;
            }
            if (routes == null) routes = new org.json.JSONArray().put(address);
            final boolean embeddedAllowed = ConnectionStore.allowsEmbedded(saved);
            final String fullRoutes = routes.toString();
            final String candidateRoutes = pinned != null ? new org.json.JSONArray().put(pinned).toString() : new org.json.JSONArray(available).toString();
            final String manualRoutes = pinned != null || manual.isEmpty() ? "" : new org.json.JSONArray(manual).toString();
            final String targetEntry = pinned != null ? pinned : (available.isEmpty() ? address : available.get(0));
            connectionRoutes = fullRoutes;
            startMulti(candidateRoutes, pin, credential, embeddedAllowed, pinned != null, manualRoutes, () -> {
                endpoint = targetEntry; token = credential; paired = true; restoring = true;
                computerState.setText("正在连接电脑"); verify();
            });
            return true;
        } catch (Exception e) {
            if (webView == null) closeWeb();
            showFailure(FailureKind.VERIFICATION, "无法读取已保存的电脑凭据。");
            return false;
        }
    }
    private void claim(Invitation link) {
        if (!online || node == null) {
            pairingInProgress = false;
            showFailure(FailureKind.PAIRING, "此邀请不含入网密钥，请先连接电脑所在的网络。");
            return;
        }
        try {
            endpoint = link.endpoint; token = Invitation.credential();
            allowsEmbedded = link.endpoints.stream().anyMatch(address -> address.startsWith("http://"));
            invitation.setText("");
            JSONObject body = new JSONObject().put("invitation", link.secret).put("name", "WeQ Remote Android").put("tokenHash", Invitation.hash(token)).put("scope", "web:access");
            pairingInProgress = true; busy = true; failure = null; render();
            final Client client = node; final int revision = generation; final String address = endpoint;
            worker.execute(() -> {
                try {
                    long requestedAt = System.currentTimeMillis();
                    JSONObject response = response(client.request(address, "/v1/pair", "POST", "", body.toString()));
                    String id = response.getString("id"), code = response.getString("code"); long expiry = response.getLong("expiresAt");
                    if (!id.matches("[a-f0-9-]{36}") || !code.matches("[0-9]{6}") || expiry <= 0) throw new Exception("电脑返回了不兼容的数据");
                    final long localExpiry = Math.min(Math.max(expiry, requestedAt + 30000L), requestedAt + 180000L);
                    main.post(() -> {
                        if (revision != generation) return;
                        claimID = id; expiresAt = localExpiry; busy = false; invitation.setText(""); invitation.clearFocus();
                        ((InputMethodManager)getSystemService(INPUT_METHOD_SERVICE)).hideSoftInputFromWindow(invitation.getWindowToken(), 0);
                        codeView.setText(code); render(); pollApproval();
                    });
                } catch (Exception e) { fail(revision, e.getMessage()); }
            });
        } catch (Exception e) { fail(generation, "请重试配对。"); }
    }
    private void pollApproval() {
        if (!visible || claimID == null || node == null || approvalInFlight) return;
        // 回前台也要查询已经到期的申请，电脑可能在到期前保存了批准。
        main.removeCallbacks(approvalPoll);
        approvalInFlight = true;
        final Client client = node; final int revision = generation; final String id = claimID, address = endpoint, credential = token;
        worker.execute(() -> {
            final String raw;
            try {
                raw = client.request(address, "/v1/pair/" + id, "GET", credential, "");
            } catch (Exception e) {
                main.post(() -> {
                    if (revision != generation || !id.equals(claimID)) return;
                    approvalInFlight = false;
                    scheduleApprovalPoll();
                });
                return;
            }
            try {
                JSONObject approval = response(raw);
                if (!id.equals(approval.getString("id")) || !"web:access".equals(approval.getString("scope"))) throw new Exception("电脑返回了不兼容的数据，请升级电脑端");
                boolean approved = approval.getBoolean("approved");
                main.post(() -> {
                    if (revision != generation || !id.equals(claimID)) return;
                    approvalInFlight = false;
                    if (!approved) { scheduleApprovalPoll(); return; }
                    try {
                        if (!BuildConfig.TESTING || fingerprint != null) {
                            JSONObject computer = ConnectionStore.computer(endpoint, token, fingerprint, connectionRoutes, allowsEmbedded, enrollmentState());
                            saveComputers(savedComputers.save(computer, true));
                        }
                        addingComputer = false;
                        claimID = null; paired = true; computerVerified = true; restoring = true;
                        if (visible) finishPairing(); else render();
                    } catch (Exception e) { fail(revision, "无法保存电脑凭据，请重试"); }
                });
            } catch (Exception e) {
                main.post(() -> {
                    if (revision != generation || !id.equals(claimID)) return;
                    if (AUTHORIZATION_REJECTED.equals(e.getMessage()) && System.currentTimeMillis() >= expiresAt) showApprovalExpired();
                    else fail(revision, e.getMessage());
                });
            }
        });
    }
    private void scheduleApprovalPoll() {
        if (!visible) return;
        if (System.currentTimeMillis() >= expiresAt) showApprovalExpired();
        else main.postDelayed(approvalPoll, 1500);
    }
    private void showApprovalExpired() {
        stopNetwork(true);
        showFailure(FailureKind.PAIRING, "配对确认已超时，请重新生成邀请。");
    }
    private void finishPairing() {
        pairingInProgress = false;
        verify();
    }
    private void verify() {
        if (node == null || !paired || busy || !visible || hasWebFailure()) return;
        main.removeCallbacks(reconnectPoll);
        final Client client = node; final int revision = generation; final String address = endpoint, credential = token;
        final String knownPin = fingerprint == null ? "" : fingerprint;
        final boolean useEmbedded = allowsEmbedded;
        final long timeout = health.requestTimeout();
        final boolean recoverRoutes = health.recovering();
        final boolean pinnedRoute = preferredEndpoint != null;
        final java.util.List<String> knownEndpoints = new java.util.ArrayList<>(ConnectionStore.availableEndpoints(savedComputers.current()));
        final boolean liveCheck = webLoaded;
        final WebGateway gateway = webGateway;
        final int epoch = healthEpoch;
        final LanDiscovery.CancelToken discoveryCancel = routeDiscoveryCancel;
        if (webLoaded) { health.beginCheck(SystemClock.elapsedRealtime()); scheduleConnectionWarning(); }
        busy = true; failure = null; render();
        worker.execute(() -> {
            FailureKind failureKind = FailureKind.CONNECTION;
            try {
                long started = SystemClock.elapsedRealtime();
                String raw;
                if (liveCheck) {
                    try {
                        raw = client.checkConnection(address, credential, timeout, recoverRoutes);
                    } catch (Exception checkErr) {
                        boolean canDiscover = recoverRoutes && !pinnedRoute && !knownPin.isEmpty()
                            && isNonFatalRouteError(checkErr) && revision == generation && epoch == healthEpoch;
                        if (canDiscover && tryDiscoverAndSelect(client, knownPin, knownEndpoints, Math.max(timeout, 5000L), discoveryCancel)) {
                            raw = client.request(address, "/v1/status", "GET", credential, "");
                        } else {
                            throw checkErr;
                        }
                    }
                } else {
                    raw = client.request(address, "/v1/status", "GET", credential, "");
                }
                failureKind = FailureKind.VERIFICATION;
                JSONObject status = response(raw);
                long milliseconds = SystemClock.elapsedRealtime() - started;
                if (!"WeQ Remote".equals(status.getString("product")) || status.getInt("protocol") != 1 || !"status:read".equals(status.getString("scope")) || !status.getBoolean("online")) throw new Exception("电脑返回了不兼容的数据");
                String webRelease = status.optString("webRelease", "");
                String startupPath = WebStartup.onlinePath(status.opt("webAccountEntry"));
                String themeAccent = ThemeAccent.fromStatus(status.opt("themeAccent"));
                JSONObject catalog = status.optJSONObject("connectionRoutes");
                String refreshedRoutes = client.refreshRoutes(address, credential, knownPin, catalog == null ? "" : catalog.toString(), useEmbedded);
                JSONObject updated = refreshedRoutes.isEmpty() ? null : new JSONObject(refreshedRoutes);
                if (gateway != null) {
                    client.attachWebRelease(gateway, address, webRelease);
                }
                boolean webReady = gateway != null;
                boolean embedded = client.usesEmbeddedNetwork();
                String actual = client.activeEndpoint();
                String tailnet = liveCheck ? (embedded ? "Running" : "Stopped") : tailnetState(client, embedded);
                main.post(() -> {
                    if (revision != generation || !credential.equals(token)) return;
                    if (liveCheck && epoch != healthEpoch) { busy = false; requestConnectionCheck(true); return; }
                    if (hasWebFailure()) return;
                    receiveThemeAccent(themeAccent);
                    unversionedComputerWeb = webRelease.isEmpty();
                    computerVerified = true;
                    routeSwitchError = null;
                    try {
                        saveConnectionRoutes(updated, credential);
                    } catch (Exception e) {
                        if (updatingConnection) { fail(revision, "无法保存新的电脑地址，请重试"); return; }
                    }
                    busy = false; render();
                    if (visible) {
                        activeEndpoint = actual == null || actual.isEmpty() ? address : actual;
                        connectionRoute = Invitation.routeKind(activeEndpoint);
                        networkState.setText("Tailscale：" + ("Running".equals(tailnet) ? "已连接" : embedded ? "状态待确认" : "未使用（系统网络）"));
                        if (health.suspected) connectionRecovery++;
                        if (liveCheck && foregroundPending) {
                            foregroundPending = false;
                            foregroundRevision++;
                        }
                        health.succeeded(System.currentTimeMillis(), milliseconds, SystemClock.elapsedRealtime());
                        publishConnectionHealth();
                        scheduleConnectionWarning();
                        render();
                        main.removeCallbacks(reconnectPoll);
                        main.postDelayed(reconnectPoll, 15000);
                    }
                    boolean open = WebStartup.shouldOpenWeb(restoring, webView != null, webReady);
                    restoring = false;
                    if (open && visible && webGateway == null) openWeb(webRelease, startupPath);
                });
            } catch (Exception e) {
                final FailureKind kind = failureKind;
                main.post(() -> {
                    if (revision != generation) return;
                    if (liveCheck && epoch != healthEpoch) { busy = false; requestConnectionCheck(true); return; }
                    computerVerified = false;
                    fail(revision, e.getMessage(), kind);
                });
            }
        });
    }
    private void saveConnectionRoutes(JSONObject updated, String credential) throws Exception {
        if (!Objects.equals(savedComputers.selected, credential)) return;
        org.json.JSONArray routes = updated == null ? null : updated.getJSONArray("endpoints");
        String nextRoutes = routes == null ? connectionRoutes : routes.toString();
        String nextPin = updated == null ? fingerprint : updated.getString("fingerprint");
        if (updatingConnection || !Objects.equals(connectionRoutes, nextRoutes) || !Objects.equals(fingerprint, nextPin)) {
            String savedEndpoint = routes == null ? endpoint : routes.getString(0);
            JSONObject current = savedComputers.current();
            boolean effectiveAllowsEmbedded = updatingConnection ? allowsEmbedded : ConnectionStore.allowsEmbedded(current);
            String effectiveEnrollment = enrollmentState();
            if (!updatingConnection && effectiveEnrollment == null && current != null) {
                effectiveEnrollment = ConnectionStore.validEnrollment(current.optString("enrollment"));
            }
            java.util.List<String> nextReported = new java.util.ArrayList<>();
            if (routes != null) {
                for (int i = 0; i < routes.length(); i++) nextReported.add(routes.getString(i));
            } else if (savedEndpoint != null) {
                nextReported.add(savedEndpoint);
            }
            java.util.List<String> keptManual = ConnectionStore.keepValidManualEndpoints(
                current, nextReported, nextPin != null && !nextPin.isEmpty(), effectiveAllowsEmbedded);
            String candidatePreferred = updatingConnection ? preferredEndpoint : ConnectionStore.validPreferredEndpoint(current);
            String savedPreferred = null;
            if (candidatePreferred != null && !candidatePreferred.isEmpty()) {
                boolean allowedByMode = (Invitation.isDirectEndpoint(candidatePreferred) && nextPin != null && !nextPin.isEmpty())
                    || (Invitation.isTailnetEndpoint(candidatePreferred) && effectiveAllowsEmbedded);
                boolean keptOnUpdate = !updatingConnection || nextReported.contains(candidatePreferred) || keptManual.contains(candidatePreferred);
                if (allowedByMode && keptOnUpdate) savedPreferred = candidatePreferred;
            }
            JSONObject computer = ConnectionStore.computer(savedEndpoint, credential, nextPin, nextRoutes, effectiveAllowsEmbedded, effectiveEnrollment, savedPreferred, keptManual);
            String savedName = current == null ? "" : current.optString("name", "");
            if (!savedName.isEmpty()) computer.put("name", savedName);
            boolean wasUpdating = updatingConnection;
            saveComputers(savedComputers.save(computer, false));
            fingerprint = nextPin;
            connectionRoutes = nextRoutes;
            preferredEndpoint = savedPreferred;
            updatingConnection = false;
            if (wasUpdating && !keptManual.isEmpty()) {
                syncManualEndpointsToLiveClient(node, keptManual, effectiveAllowsEmbedded);
            }
        }
    }
    private void openWeb(String webRelease, String startupPath) {
        final Client client = node; final int revision = generation;
        final String address = endpoint, credential = token, localSecret = Invitation.credential();
        final String bootstrap = webBootstrapScript();
        busy = true; webLoadingStage = "正在准备网页连接"; render();
        worker.execute(() -> {
            WebGateway candidate = null;
            try {
                candidate = Androidnet.newWebGateway(credential, localSecret);
                candidate.setBootstrapScript(bootstrap);
                client.attachStartupWeb(candidate, address, webRelease);
                final WebGateway gateway = candidate;
                main.post(() -> {
                    if (revision != generation || !visible) { gateway.close(); return; }
                    webGateway = gateway;
                    busy = false;
                    showWeb(gateway.origin(), localSecret, revision, true, startupPath);
                });
            } catch (Exception e) {
                if (candidate != null) candidate.close();
                failWebGateway(revision);
            }
        });
    }

    private String webBootstrapScript() {
        if (cachedBootstrapScript == null) cachedBootstrapScript = WebFeatures.bootstrapScript(this);
        return cachedBootstrapScript;
    }

    private void showWeb(String origin, String localSecret, int revision, boolean showProgress, String startupPath) {
        main.removeCallbacks(revealFallbackMenu);
        main.removeCallbacks(restoreLoadingOverlay);
        fallbackMenuDelayed = false;
        setupOverlayDelayed = false;
        webThemeMode = null;
        webLoaded = false;
        webMenuReady = false;
        webKeyboardManaged = false;
        webKeyboardEpoch++;
        webStartupProblem = null;
        applyWebThemeAppearance();
        renderConnectionMenu();
        startWebStartupTimeout();
        android.webkit.CookieManager cookies = android.webkit.CookieManager.getInstance();
        cookies.removeAllCookies(ignored -> {
            if (revision != generation || !visible || webGateway == null || hasWebFailure()) return;
            cookies.setCookie(origin, "weq_remote_local=" + localSecret + "; HttpOnly; SameSite=Strict; Path=/", accepted -> {
                if (revision != generation || !visible || webGateway == null || hasWebFailure()) return;
                if (!accepted) { finishWebFailure(FailureKind.WEB_LOAD, webRecovery()); return; }
                disposeWebPage(false);
                webView = new android.webkit.WebView(this);
                webView.setBackgroundColor(webBackgroundColor());
                final android.webkit.WebView page = webView;
                localCacheSettings = new LocalCacheSettings(this, page, origin, localSecret);
                android.webkit.WebSettings settings = webView.getSettings();
                settings.setJavaScriptEnabled(true); settings.setDomStorageEnabled(true);
                settings.setUseWideViewPort(true);
                settings.setLoadWithOverviewMode(true);
                settings.setSupportZoom(false);
                settings.setBuiltInZoomControls(false);
                settings.setDisplayZoomControls(false);
                settings.setTextZoom(100);
                lastWebWidthPx = surface != null && surface.getWidth() > 0
                    ? surface.getWidth()
                    : getResources().getDisplayMetrics().widthPixels;
                webView.addOnLayoutChangeListener((v, left, top, right, bottom, oldLeft, oldTop, oldRight, oldBottom) -> {
                    int width = right - left;
                    if (webView != page || width <= 0 || width == lastWebWidthPx) return;
                    lastWebWidthPx = width;
                    if (pageZoomPercent != PageZoom.DEFAULT_PERCENT && webFeatures != null) {
                        webFeatures.applyPageZoom(webPageZoomViewport());
                    }
                    if (webKeyboardManaged && webShell != null) webShell.requestApplyInsets();
                });
                settings.setUserAgentString(settings.getUserAgentString() + " WeQRemote");
                settings.setAllowFileAccess(false); settings.setAllowContentAccess(false);
                settings.setMixedContentMode(android.webkit.WebSettings.MIXED_CONTENT_NEVER_ALLOW);
                cookies.setAcceptThirdPartyCookies(webView, false);
                webFeatures = new WebFeatures(this, webView, origin, webGateway);
                final int originPort = Uri.parse(origin).getPort();
                webView.setWebViewClient(new android.webkit.WebViewClient() {
                    private boolean allowed(Uri url) { return url != null && "http".equals(url.getScheme()) && "127.0.0.1".equals(url.getHost()) && url.getPort() == originPort; }
                    @Override public void onPageStarted(android.webkit.WebView view, String url, android.graphics.Bitmap icon) {
                        if (webView != page) return;
                        dismissZoomOverlay(true);
                        boolean wasLoaded = webLoaded;
                        boolean delayOverlay = wasLoaded || setupOverlayDelayed;
                        boolean keepDelay = (webLoaded && webMenuReady) || fallbackMenuDelayed;
                        webStartupRevision++;
                        foregroundPending = false;
                        foregroundRevision = 0;
                        webLoaded = false;
                        webMenuReady = false;
                        webKeyboardManaged = false;
                        webKeyboardEpoch++;
                        main.removeCallbacks(restoreLoadingOverlay);
                        if (delayOverlay) {
                            // 对齐 iOS：同源切页或重载先保留画面 250ms 防闪，超时仍未就绪再盖回原生加载页。
                            setupOverlayDelayed = true;
                            if (setupView.getParent() != null) {
                                setupView.animate().cancel();
                                surface.removeView(setupView);
                                setupView.setAlpha(1f);
                            }
                            main.postDelayed(restoreLoadingOverlay, LOADING_OVERLAY_DELAY_MS);
                        } else {
                            setupOverlayDelayed = false;
                        }
                        main.removeCallbacks(revealFallbackMenu);
                        if (keepDelay) {
                            fallbackMenuDelayed = true;
                            main.postDelayed(revealFallbackMenu, 150);
                        } else {
                            fallbackMenuDelayed = false;
                        }
                        webStartupProblem = null;
                        webDownload = null; webDevelopmentProgress = null;
                        webLoadingStage = WebDownloadProgress.LOADING_MESSAGE;
                        render();
                        startWebStartupTimeout();
                    }
                    @Override public void onPageCommitVisible(android.webkit.WebView view, String url) {
                        // 不等待图片等尾部资源完成，尽早订阅并补读网页已经发出的启动状态。
                        if (webView == page && allowed(Uri.parse(url)) && webFeatures != null) {
                            webFeatures.observeMenu(webStartupRevision);
                            webFeatures.observeStartup();
                        }
                    }
                    @Override public void onPageFinished(android.webkit.WebView view, String url) {
                        if (view != page || webView != page || !allowed(Uri.parse(url))) return;
                        if (webFeatures != null) webFeatures.pageReady();
                    }
                    @Override public void onReceivedError(android.webkit.WebView view, android.webkit.WebResourceRequest request, android.webkit.WebResourceError error) {
                        if (webView == page && request.isForMainFrame() && !webLoaded) failWebLoad(FailureKind.WEB_LOAD, webRecovery());
                        else if (webView == page && allowed(request.getUrl()) && !webLoaded) recordWebResourceFailure(page, request.getUrl().getPath(), 0);
                    }
                    @Override public void onReceivedHttpError(android.webkit.WebView view, android.webkit.WebResourceRequest request, android.webkit.WebResourceResponse response) {
                        if (webView == page && request.isForMainFrame() && !webLoaded && response.getStatusCode() >= 400)
                            failWebLoad(FailureKind.WEB_LOAD, webRecovery());
                        else if (webView == page && allowed(request.getUrl()) && !webLoaded && response.getStatusCode() >= 400)
                            recordWebResourceFailure(page, request.getUrl().getPath(), response.getStatusCode());
                    }
                    @Override public boolean onRenderProcessGone(android.webkit.WebView view, android.webkit.RenderProcessGoneDetail detail) {
                        if (webView == page) {
                            disposeWebPage(true);
                            android.webkit.CookieManager.getInstance().removeAllCookies(null);
                            finishWebFailure(FailureKind.WEB_LOAD, webRecovery());
                        }
                        return true;
                    }
                    @Override public boolean shouldOverrideUrlLoading(android.webkit.WebView view, android.webkit.WebResourceRequest request) { return request.isForMainFrame() ? webFeatures == null || webFeatures.navigate(request.getUrl()) : !allowed(request.getUrl()); }
                    @Override public android.webkit.WebResourceResponse shouldInterceptRequest(android.webkit.WebView view, android.webkit.WebResourceRequest request) {
                        Uri target = request.getUrl();
                        if (allowed(target) || (!request.isForMainFrame() && target != null && "https".equalsIgnoreCase(target.getScheme()))) return null;
                        return new android.webkit.WebResourceResponse("text/plain", "UTF-8", 403, "Forbidden", java.util.Collections.emptyMap(), new java.io.ByteArrayInputStream(new byte[0]));
                    }
                });
                // 缓存启动只显示网页和临时菜单，不挂载整张连接页。
                LinearLayout shell = new LinearLayout(this); shell.setOrientation(LinearLayout.VERTICAL); shell.setBackgroundColor(webBackgroundColor());
                shell.addView(webView, new LinearLayout.LayoutParams(-1, 0, 1f));
                applyWebInsets(shell);
                webShell = shell;
                maybeShowWebViewNotice();
                surface.addView(shell, 0, new android.widget.FrameLayout.LayoutParams(-1, -1));
                if (showProgress) showSetup();
                else {
                    setupView.animate().cancel();
                    surface.removeView(setupView);
                    setupView.setAlpha(1f);
                }
                render();
                webStartupURL = origin + startupPath;
                webView.loadUrl(webStartupURL);
            });
        });
    }

    private void startWebStartupTimeout() {
        main.removeCallbacks(webStartupTimeout);
        main.postDelayed(webStartupTimeout, 45000);
    }

    void receiveWebMenuReady(android.webkit.WebView page, int revision, boolean ready) {
        if (webView != page || webStartupRevision != revision) return;
        if (ready && webLoaded) {
            main.removeCallbacks(revealFallbackMenu);
            fallbackMenuDelayed = false;
        }
        if (webMenuReady == ready) {
            renderConnectionMenu();
            return;
        }
        webMenuReady = ready;
        renderConnectionMenu();
    }
    private String tailnetState(Client client, boolean embedded) {
        if (!embedded) return "Stopped";
        try { return new JSONObject(client.status()).optString("state"); }
        catch (Exception unavailable) { return "Unknown"; }
    }
    void receiveWebStartup(android.webkit.WebView page, String state, String message) {
        if (webView != page || webLoaded || hasWebFailure()) return;
        if ("loading".equals(state)) {
            if (message == null || message.isEmpty()) return;
            webLoadingStage = message.substring(0, Math.min(message.length(), 100));
            renderSetupProgress();
        } else if ("ready".equals(state) || "action-required".equals(state)) showWebPage();
        else if ("error".equals(state)) {
            // 旧网页用文案区分资源与渲染异常；保留真实诊断、控制台摘要与 WebView 版本以便排查。
            if ("WeQ 界面资源加载失败，自动重试一次后仍未成功，请检查电脑与网络后重试。".equals(message)) {
                failWebLoad(FailureKind.WEB_LOAD, "网页资源自动重试后仍未加载完成。");
            } else {
                StringBuilder detail = new StringBuilder();
                boolean hasDetail = message != null && !message.isEmpty() && !"WeQ 界面启动异常，请重新连接。".equals(message);
                if (hasDetail) detail.append(message.substring(0, Math.min(message.length(), 450)));
                if (webStartupProblem != null && !webStartupProblem.isEmpty()) {
                    if (detail.length() == 0) detail.append(webStartupProblem);
                    else if (!detail.toString().contains(webStartupProblem)) detail.append("\n").append(webStartupProblem);
                }
                if (detail.length() == 0) detail.append("WeQ 界面启动异常，请重新连接。");
                String version = webViewVersion();
                if (!version.isEmpty()) detail.append("\nWebView 版本：").append(version);
                detail.append("\n").append(webRecovery());
                failWebLoad(FailureKind.WEB_STARTUP, detail.toString());
            }
        }
    }
    void receiveWebDownload(android.webkit.WebView page, WebDownloadProgress value) {
        if (webView != page || webLoaded) return;
        webDownload = value;
        renderSetupProgress();
    }
    void receiveWebDevelopmentProgress(android.webkit.WebView page, WebDownloadProgress.Development value) {
        if (webView != page || webLoaded || (webDevelopmentProgress != null && value.completed <= webDevelopmentProgress.completed)) return;
        webDevelopmentProgress = value;
        renderSetupProgress();
    }
    void recordWebConsoleFailure(android.webkit.WebView page, String message) {
        if (webView != page || webLoaded) return;
        String problem = WebStartup.consoleProblem(message);
        if (problem != null) webStartupProblem = problem;
    }
    private void recordWebResourceFailure(android.webkit.WebView page, String path, int status) {
        if (webView != page || webLoaded) return;
        String problem = WebStartup.resourceProblem(path, status);
        if (problem == null) return;
        final int revision = webStartupRevision;
        // 新电脑网页负责一次资源重试及最终错误；旧网页仍沿用原生失败提示。
        page.evaluateJavascript("window.weqRemoteStartupRecovery === true", managed -> {
            if (webView != page || webLoaded || webStartupRevision != revision) return;
            if (!"true".equals(managed)) failWebLoad(FailureKind.WEB_LOAD, problem);
        });
    }
    private void showWebPage() {
        if (webLoaded) return;
        main.removeCallbacks(webStartupTimeout);
        main.removeCallbacks(restoreLoadingOverlay);
        setupOverlayDelayed = false;
        webLoaded = true;
        webDevelopmentProgress = null;
        health.resume(SystemClock.elapsedRealtime());
        publishConnectionHealth();
        scheduleConnectionWarning();
        main.removeCallbacks(reconnectPoll);
        if (visible && !reconnectPaused) main.postDelayed(reconnectPoll, 15000);
        if (webMenuReady) {
            main.removeCallbacks(revealFallbackMenu);
            fallbackMenuDelayed = false;
        }
        applyWebThemeAppearance();
        if (setupView.getParent() != null) {
            setupView.animate().cancel();
            if (android.animation.ValueAnimator.areAnimatorsEnabled()) {
                setupView.animate().alpha(0f).setDuration(150).withEndAction(() -> {
                    if (webLoaded && setupView.getParent() != null) {
                        surface.removeView(setupView);
                        setupView.setAlpha(1f);
                    }
                }).start();
            } else {
                surface.removeView(setupView);
                setupView.setAlpha(1f);
            }
        }
        render();
    }
    private void maybeShowWebViewNotice() {
        if (webViewNoticeDismissed || webViewNotice != null || !(webShell instanceof LinearLayout)) return;
        String version = webViewVersion();
        int major = WebStartup.webViewMajor(version);
        final String ignoredPref = "ignoredWebViewNoticeMajor";
        String message = WebStartup.outdatedWebViewNotice(version, getPreferences(MODE_PRIVATE).getInt(ignoredPref, 0));
        if (message == null) return;
        boolean dark = (getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES;
        int ink = dark ? Color.rgb(255, 224, 150) : Color.rgb(102, 68, 0);
        LinearLayout bar = new LinearLayout(this);
        bar.setOrientation(LinearLayout.VERTICAL);
        bar.setPadding(dp(12), dp(10), dp(4), dp(4));
        bar.setBackgroundColor(dark ? Color.rgb(58, 46, 20) : Color.rgb(255, 244, 214));
        TextView note = text(message, 12);
        note.setTextColor(ink);
        note.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        LinearLayout.LayoutParams noteParams = new LinearLayout.LayoutParams(-1, -2);
        noteParams.setMarginEnd(dp(8));
        bar.addView(note, noteParams);
        LinearLayout actions = new LinearLayout(this);
        actions.setOrientation(LinearLayout.HORIZONTAL);
        actions.setGravity(android.view.Gravity.END | android.view.Gravity.CENTER_VERTICAL);
        TextView ignore = webViewNoticeAction("忽略此版本", "忽略当前 WebView 版本提示", ink, false);
        ignore.setOnClickListener(view -> {
            getPreferences(MODE_PRIVATE).edit().putInt(ignoredPref, major).apply();
            closeWebViewNotice(bar);
        });
        LinearLayout.LayoutParams ignoreParams = new LinearLayout.LayoutParams(-2, -2);
        ignoreParams.setMarginEnd(dp(4));
        actions.addView(ignore, ignoreParams);
        TextView dismiss = webViewNoticeAction("知道了", "关闭 WebView 版本提示", ink, true);
        dismiss.setOnClickListener(view -> closeWebViewNotice(bar));
        actions.addView(dismiss, new LinearLayout.LayoutParams(-2, -2));
        bar.addView(actions, new LinearLayout.LayoutParams(-1, -2));
        webViewNotice = bar;
        ((LinearLayout) webShell).addView(bar, new LinearLayout.LayoutParams(-1, -2));
    }
    private TextView webViewNoticeAction(String label, String description, int color, boolean bold) {
        TextView action = new TextView(this);
        action.setText(label);
        action.setTextSize(12);
        if (bold) action.setTypeface(action.getTypeface(), android.graphics.Typeface.BOLD);
        action.setTextColor(color);
        action.setPadding(dp(12), dp(8), dp(12), dp(8));
        action.setMinHeight(dp(36));
        action.setGravity(android.view.Gravity.CENTER);
        action.setFocusable(true);
        action.setContentDescription(description);
        return action;
    }
    private void closeWebViewNotice(View bar) {
        webViewNoticeDismissed = true;
        if (bar.getParent() instanceof android.view.ViewGroup) ((android.view.ViewGroup) bar.getParent()).removeView(bar);
        if (webViewNotice == bar) webViewNotice = null;
    }
    private String webRecovery() {
        return computerVerified ? "本次已连到电脑，无需重新扫码。" : "可使用已保存的配对重试，无需重新扫码。";
    }

    private void failWebGateway(int revision) {
        main.post(() -> {
            if (revision != generation || hasWebFailure()) return;
            if (webLoaded) { fail(revision, "无法准备网页连接。"); return; }
            computerVerified = true;
            finishWebFailure(FailureKind.WEB_LOAD, webRecovery());
        });
    }

    private void failWebLoad(FailureKind kind, String detail) {
        final android.webkit.WebView failedPage = webView;
        final int revision = webStartupRevision;
        main.post(() -> {
            if (webView == null || webView != failedPage || webLoaded || webStartupRevision != revision) return;
            finishWebFailure(kind, detail);
        });
    }

    private void finishWebFailure(FailureKind kind, String detail) {
        main.removeCallbacks(reconnectPoll);
        main.removeCallbacks(webStartupTimeout);
        main.removeCallbacks(revealFallbackMenu);
        main.removeCallbacks(restoreLoadingOverlay);
        fallbackMenuDelayed = false;
        setupOverlayDelayed = false;
        webThemeMode = null;
        busy = false; restoring = false; webLoaded = false; webMenuReady = false;
        failure = new HomeFailure(kind, detail);
        if (webView == null) {
            reconnectPaused = true;
            enabled = false;
            closeWeb();
        } else { applyWebThemeAppearance(); updateCachedWebAvailability(); showSetup(); }
        render();
    }
    private boolean isWebDark() {
        boolean webVisible = webLoaded || (setupView != null && setupView.getParent() == null);
        if (webVisible) {
            if ("dark".equals(webThemeMode)) return true;
            if ("light".equals(webThemeMode)) return false;
        }
        return (getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES;
    }
    private int webBackgroundColor() {
        return isWebDark() ? Color.rgb(18, 20, 22) : Color.rgb(245, 247, 247);
    }
    void receiveWebThemeMode(android.webkit.WebView page, String mode) {
        if (webView != page || mode == null || mode.equals(webThemeMode)) return;
        webThemeMode = mode;
        applyWebThemeAppearance();
    }
    private void applyWebThemeAppearance() {
        boolean dark = isWebDark();
        int bg = webBackgroundColor();
        if (surface != null) surface.setBackgroundColor(bg);
        if (webShell != null) webShell.setBackgroundColor(bg);
        if (webView != null) webView.setBackgroundColor(bg);
        if (fallbackMenu instanceof android.widget.ImageButton)
            ((android.widget.ImageButton) fallbackMenu).setColorFilter(dark ? Color.WHITE : Color.BLACK);
        if (android.os.Build.VERSION.SDK_INT >= 30) {
            android.view.WindowInsetsController controller = getWindow().getDecorView().getWindowInsetsController();
            if (controller != null) {
                int mask = android.view.WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS | android.view.WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS;
                controller.setSystemBarsAppearance(dark ? 0 : mask, mask);
            }
        }
    }
    private String webViewVersion() {
        try {
            android.content.pm.PackageInfo info = android.webkit.WebView.getCurrentWebViewPackage();
            return info == null || info.versionName == null ? "" : info.versionName;
        } catch (Exception e) { return ""; }
    }
    // Chromium 136 起全屏 WebView 可以把系统栏安全区透传给网页的 env(safe-area-inset-*).
    private boolean webViewHandlesSafeArea() {
        return WebStartup.webViewMajor(webViewVersion()) >= 136;
    }
    void receiveWebKeyboardManaged(android.webkit.WebView page, boolean managed) {
        if (webView != page) return;
        webKeyboardManaged = managed;
        if (managed) webKeyboardEpoch++;
        if (webShell != null) webShell.requestApplyInsets();
    }
    private void applyWebInsets(LinearLayout shell) {
        WindowInsetsHelper.attachWebKeyboard(shell, insetWebView, new WindowInsetsHelper.KeyboardBridge() {
            @Override public boolean isManaged() { return webKeyboardManaged; }
            @Override public int managedEpoch() { return webKeyboardEpoch; }
            @Override public double zoomScale() { return PageZoom.scale(pageZoomPercent); }
            @Override public void onKeyboard(String phase, double heightCss, double targetCss, double safeBottomCss) {
                if (webFeatures != null) webFeatures.updateKeyboard(phase, heightCss, targetCss, safeBottomCss);
            }
        });
    }
    private void closeWeb() {
        main.removeCallbacks(healthDeadline);
        main.removeCallbacks(webStartupTimeout);
        main.removeCallbacks(revealFallbackMenu);
        main.removeCallbacks(restoreLoadingOverlay);
        fallbackMenuDelayed = false;
        setupOverlayDelayed = false;
        webThemeMode = null;
        webLoaded = false;
        foregroundPending = false;
        foregroundRevision = 0;
        webMenuReady = false;
        webKeyboardManaged = false;
        webDownload = null;
        webDevelopmentProgress = null;
        if (webView != null) {
            disposeWebPage(false);
            android.webkit.CookieManager.getInstance().removeAllCookies(null);
        }
        WebGateway gateway = webGateway;
        webGateway = null;
        if (gateway != null) gateway.close();
        applyWebThemeAppearance();
        updateCachedWebAvailability();
        showSetup();
        render();
    }

    private void disposeWebPage(boolean rendererGone) {
        dismissZoomOverlay(true);
        localCacheSettings = null;
        reloadingWebRelease = false;
        webStartupURL = null;
        if (webFeatures != null) { webFeatures.close(rendererGone); webFeatures = null; }
        if (webView != null) {
            android.webkit.WebView page = webView;
            webView = null;
            if (page.getParent() instanceof android.view.ViewGroup) ((android.view.ViewGroup) page.getParent()).removeView(page);
            if (!rendererGone) page.stopLoading();
            page.destroy();
        }
        if (webShell != null) { surface.removeView(webShell); webShell = null; }
        webViewNotice = null;
    }
    @Override public void onBackPressed() {
        if (zoomOverlay != null) { dismissZoomOverlay(true); return; }
        if (webFeatures != null && webFeatures.exitFullscreen()) return;
        if (webView != null) {
            final android.webkit.WebView page = webView;
            page.evaluateJavascript("Boolean(window.weqMobileNavigation && window.weqMobileNavigation.back())", result -> {
                if (webView == page && !"true".equals(result)) MainActivity.super.onBackPressed();
            });
        }
        else super.onBackPressed();
    }
    private JSONObject response(String raw) throws Exception {
        JSONObject envelope = new JSONObject(raw); int status = envelope.getInt("status");
        if (status == 401) throw new Exception(AUTHORIZATION_REJECTED);
        if (status < 200 || status >= 300) throw new Exception("电脑返回 HTTP " + status + "。");
        return new JSONObject(envelope.getString("body"));
    }
    private void fail(int revision, String message) { fail(revision, message, FailureKind.VERIFICATION); }

    private void fail(int revision, String message, FailureKind kind) { main.post(() -> {
        if (revision != generation) return;
        boolean rejected = AUTHORIZATION_REJECTED.equals(message);
        boolean updateFailed = updatingConnection;
        boolean wasPaired = !addingComputer && (rememberedComputer || (paired && claimID == null));
        boolean revoked = rejected && wasPaired && !updateFailed;
        if (!revoked && hasWebFailure()) return;
        if (!rejected && webGateway != null) {
            busy = false;
            if (restoring && !paired && node != null) {
                Client previous = node;
                node = null;
                closeClient(previous);
            }
            if (visible && webLoaded) { health.checkFailed(SystemClock.elapsedRealtime()); scheduleConnectionWarning(); render(); }
            main.removeCallbacks(reconnectPoll);
            if (visible) main.postDelayed(reconnectPoll, webLoaded ? health.checkInterval() : 5000);
            return;
        }
        if (revoked && rememberedComputer) {
            if (!forgetSelectedComputer()) return;
        } else { stopNetwork(true); useSavedNetwork(); }
        if (revoked) showFailure(FailureKind.AUTHORIZATION, AUTHORIZATION_REJECTED);
        else if (rejected && updateFailed) showFailure(FailureKind.VERIFICATION, "新入口未接受现有授权，原连接已保留。");
        else showFailure(wasPaired ? kind : FailureKind.PAIRING, rejected ? "电脑未接受本次配对，请生成新的配对码。" : message == null ? "请重试。" : message);
        if (updateFailed) { reconnectPaused = true; return; }
        if (!BuildConfig.TESTING && visible) main.postDelayed(reconnectPoll, 5000);
    }); }
    @Override protected void onActivityResult(int request, int result, Intent data) {
        super.onActivityResult(request, result, data);
        if (webFeatures != null && webFeatures.result(request, result, data)) return;
        if ((request == SCAN_PAIR || request == SCAN_UPDATE) && result == RESULT_OK && data != null) {
            String text = data.getStringExtra("invitation");
            main.post(() -> { invitation.setText(text); pair(request == SCAN_UPDATE); });
            return;
        }
        if ((request == PICK_QR_PAIR || request == PICK_QR_UPDATE) && result == RESULT_OK && data != null && data.getData() != null) {
            final Uri uri = data.getData();
            final boolean updating = request == PICK_QR_UPDATE;
            final int decodeGen = ++photoDecodeGeneration;
            decodingPhoto = true;
            render();
            probeWorker.execute(() -> {
                QrCodeDecoder.DecodeResult decoded = ScannerActivity.decodeUri(getApplicationContext(), uri);
                main.post(() -> {
                    if (decodeGen != photoDecodeGeneration || isFinishing() || isDestroyed()) return;
                    decodingPhoto = false;
                    render();
                    if (decoded.ok()) {
                        invitation.setText(decoded.invitation);
                        pair(updating);
                    } else {
                        showFailure(updating ? FailureKind.VERIFICATION : FailureKind.PAIRING, decoded.error);
                    }
                });
            });
        }
    }
    @Override public void onRequestPermissionsResult(int request, String[] permissions, int[] results) {
        super.onRequestPermissionsResult(request, permissions, results);
        if (request == WebFeatures.MEDIA && webFeatures != null) webFeatures.grantMedia();
    }
}

package io.github.weqdevs.remote;

import java.util.Locale;

/** 初始化失败只展示固定诊断，不把控制台中的凭据或业务原文带到连接首页。 */
final class WebStartup {
    static final int MIN_CSS_WEBVIEW_MAJOR = 111;

    static int webViewMajor(String version) {
        if (version == null) return 0;
        String trimmed = version.trim();
        if (trimmed.isEmpty()) return 0;
        int dot = trimmed.indexOf('.');
        String major = dot >= 0 ? trimmed.substring(0, dot) : trimmed;
        try {
            int parsed = Integer.parseInt(major);
            return parsed > 0 ? parsed : 0;
        } catch (NumberFormatException ignored) {
            return 0;
        }
    }

    static String outdatedWebViewNotice(String version) {
        return outdatedWebViewNotice(version, 0);
    }

    static String outdatedWebViewNotice(String version, int ignoredMajor) {
        int major = webViewMajor(version);
        if (major <= 0 || major >= MIN_CSS_WEBVIEW_MAJOR || major == ignoredMajor) return null;
        return "当前系统 WebView 版本（" + major + "）偏低，部分颜色或排版可能异常，建议更新 Android System WebView。";
    }

    static String onlinePath(Object accountEntry) {
        return Boolean.TRUE.equals(accountEntry) ? "/_weq/connect" : "/";
    }

    static boolean shouldOpenWeb(boolean restoring, boolean hasPage, boolean hasProxy) {
        return restoring || hasPage && !hasProxy;
    }

    static String consoleProblem(String message) {
        if (message == null) return null;
        String text = message.toLowerCase(Locale.ROOT);
        if (text.contains("syntaxerror") || text.contains("unexpected token") || text.contains("unexpected identifier"))
            return "WeQ 网页脚本无法解析（SyntaxError），请更新手机的 Android System WebView 或 Chrome 后重试。";
        if (text.contains("content security policy") || text.contains("mime type") || text.contains("module script"))
            return "WeQ 网页脚本被阻止或资源格式不正确。";
        if (text.contains("is not a function") || text.contains("is not defined"))
            return "WeQ 网页初始化时出现脚本异常（方法或对象不存在），可能是 Android System WebView 版本过低。";
        if (text.contains("uncaught") && (text.contains("typeerror") || text.contains("referenceerror") || text.contains("rangeerror") || text.contains("error:")))
            return "WeQ 网页初始化时出现脚本异常。";
        return null;
    }

    static String resourceProblem(String path, int status) {
        if (path == null || !path.startsWith("/assets/") || !(path.endsWith(".js") || path.endsWith(".css"))) return null;
        return "WeQ 网页代码资源加载失败" + (status > 0 ? "（HTTP " + status + "）" : "") + "。";
    }
}

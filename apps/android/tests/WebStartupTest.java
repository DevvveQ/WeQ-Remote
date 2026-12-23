package io.github.weqdevs.remote;

public final class WebStartupTest {
    public static void main(String[] args) {
        check(WebStartup.onlinePath(Boolean.TRUE).equals("/_weq/connect"));
        check(WebStartup.onlinePath(null).equals("/"));
        check(WebStartup.onlinePath(Boolean.FALSE).equals("/"));
        check(WebStartup.onlinePath("true").equals("/"));
        check(WebStartup.shouldOpenWeb(true, false, false));
        check(WebStartup.shouldOpenWeb(false, true, false));
        // 页面是否就绪与代理是否存在是两件事；初始化中返回前台仍应保留原页。
        check(!WebStartup.shouldOpenWeb(false, true, true));
        check(!WebStartup.shouldOpenWeb(false, false, false));
        check(WebStartup.consoleProblem("Uncaught SyntaxError: Unexpected token '?'").contains("无法解析"));
        check(WebStartup.consoleProblem("Failed to load module script: MIME type text/html").contains("格式不正确"));
        check(WebStartup.consoleProblem("Refused due to Content Security Policy").contains("被阻止"));
        String sensitive = "Uncaught TypeError: private-token private-message";
        check(WebStartup.consoleProblem(sensitive).contains("脚本异常"));
        check(!WebStartup.consoleProblem(sensitive).contains("private"));
        String missingApi = "Uncaught TypeError: toasts.toReversed is not a function";
        check(WebStartup.consoleProblem(missingApi).contains("脚本异常"));
        check(WebStartup.consoleProblem(missingApi).contains("WebView"));
        check(!WebStartup.consoleProblem(missingApi).contains("toasts"));
        check(WebStartup.consoleProblem("a harmless application log") == null);
        check(WebStartup.consoleProblem(null) == null);
        check(WebStartup.resourceProblem("/assets/index-test.js", 404).contains("HTTP 404"));
        check(WebStartup.resourceProblem("/assets/theme-test.css", 0).contains("资源加载失败"));
        check(WebStartup.resourceProblem("/_media/photo.js", 404) == null);
        check(WebStartup.resourceProblem("/assets/decoration.png", 404) == null);
        check(WebStartup.resourceProblem(null, 404) == null);
        check(WebStartup.webViewMajor("108.0.5359.128") == 108);
        check(WebStartup.webViewMajor("136") == 136);
        check(WebStartup.webViewMajor(" 111.0 ") == 111);
        check(WebStartup.webViewMajor("") == 0);
        check(WebStartup.webViewMajor(null) == 0);
        check(WebStartup.webViewMajor("unknown") == 0);
        check(WebStartup.outdatedWebViewNotice("108.0.5359.128").contains("108"));
        check(WebStartup.outdatedWebViewNotice("108.0.5359.128", 108) == null);
        check(WebStartup.outdatedWebViewNotice("109.0.5414.117", 108).contains("109"));
        check(WebStartup.outdatedWebViewNotice("100.0.4896.127", 108).contains("100"));
        check(WebStartup.outdatedWebViewNotice("110.0.5481.65") != null);
        check(WebStartup.outdatedWebViewNotice("111.0.5563.58") == null);
        check(WebStartup.outdatedWebViewNotice("136.0.0.0") == null);
        check(WebStartup.outdatedWebViewNotice("") == null);
        check(WebStartup.outdatedWebViewNotice(null) == null);
        System.out.println("WebStartup tests passed");
    }
    static void check(boolean value) { if (!value) throw new AssertionError(); }
}

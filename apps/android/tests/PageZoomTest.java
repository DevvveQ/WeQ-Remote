package io.github.weqdevs.remote;

public final class PageZoomTest {
    public static void main(String[] args) {
        assertEquals(70, PageZoom.clamp(0), "clamp below min");
        assertEquals(70, PageZoom.clamp(69), "clamp min boundary");
        assertEquals(100, PageZoom.clamp(100), "clamp default");
        assertEquals(150, PageZoom.clamp(150), "clamp max boundary");
        assertEquals(150, PageZoom.clamp(240), "clamp above max");
        assertEquals("85%", PageZoom.label(85), "label");
        assertEquals("150%", PageZoom.label(200), "clamped label");

        assertNear(0.8, PageZoom.scale(80), "scale 80");
        assertNear(1.25, PageZoom.scale(125), "scale 125");
        assertNear(375.0, PageZoom.toCss(300, 80), "toCss zoom out");
        assertNear(240.0, PageZoom.toCss(300, 125), "toCss zoom in");
        assertNear(0.0, PageZoom.toCss(-5, 80), "toCss negative");

        assertEquals(
            "width=device-width, initial-scale=1, minimum-scale=1, maximum-scale=1, user-scalable=no, viewport-fit=cover",
            PageZoom.viewportContent(412, 100, true),
            "default viewport"
        );
        assertEquals(
            "width=515, initial-scale=0.80, minimum-scale=0.80, maximum-scale=0.80, user-scalable=no, viewport-fit=cover",
            PageZoom.viewportContent(412, 80, true),
            "zoom out viewport"
        );
        assertEquals(
            "width=330, initial-scale=1.25, minimum-scale=1.25, maximum-scale=1.25, user-scalable=no, viewport-fit=cover",
            PageZoom.viewportContent(412, 125, true),
            "zoom in viewport reflows width"
        );
        assertEquals(
            "width=160, initial-scale=1.50, minimum-scale=1.50, maximum-scale=1.50, user-scalable=no",
            PageZoom.viewportContent(100, 150, false),
            "min width floor"
        );

        String script = PageZoom.applyViewportScript("width=515, initial-scale=0.80");
        assertContains(script, "querySelectorAll('meta[name=\"viewport\"]')", "dedupes multiple viewport metas");
        assertContains(script, "removeChild", "removes duplicate viewport metas");
        assertContains(script, "viewport-fit=cover", "preserves viewport-fit=cover");
        assertContains(script, "width=515, initial-scale=0.80", "embeds viewport content");

        String escaped = PageZoom.applyViewportScript("width=515'\n\\test");
        assertContains(escaped, "width=515\\'\\n\\\\test", "escapes quotes and newlines");

        String bootstrap = PageZoom.bootstrapViewportScript();
        assertContains(bootstrap, "MutationObserver", "observes late viewport meta");
        assertContains(bootstrap, "DOMContentLoaded", "falls back on DOMContentLoaded");
        assertContains(bootstrap, "removeChild", "bootstrap dedupes viewport metas");

        System.out.println("PageZoomTest passed");
    }

    private static void assertEquals(Object expected, Object actual, String name) {
        if (!java.util.Objects.equals(expected, actual)) {
            throw new AssertionError(name + ": expected=" + expected + " actual=" + actual);
        }
    }

    private static void assertNear(double expected, double actual, String name) {
        if (Math.abs(expected - actual) > 0.001) {
            throw new AssertionError(name + ": expected=" + expected + " actual=" + actual);
        }
    }

    private static void assertContains(String text, String needle, String name) {
        if (text == null || !text.contains(needle)) {
            throw new AssertionError(name + ": missing " + needle + " in " + text);
        }
    }
}

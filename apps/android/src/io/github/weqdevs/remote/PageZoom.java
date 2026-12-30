package io.github.weqdevs.remote;

import java.util.Locale;

final class PageZoom {
    static final int MIN_PERCENT = 70;
    static final int MAX_PERCENT = 150;
    static final int DEFAULT_PERCENT = 100;
    private static final int MIN_VIEWPORT_WIDTH_PX = 160;

    private PageZoom() { }

    static int clamp(int value) {
        return Math.max(MIN_PERCENT, Math.min(MAX_PERCENT, value));
    }

    static double scale(int percent) {
        return clamp(percent) / 100.0;
    }

    static double toCss(double nativeValue, int percent) {
        if (!Double.isFinite(nativeValue) || nativeValue <= 0) return 0;
        return nativeValue / scale(percent);
    }

    static String label(int percent) {
        return clamp(percent) + "%";
    }

    static String viewportContent(double viewWidthDp, int percent, boolean cover) {
        int clamped = clamp(percent);
        String tail = cover ? ", user-scalable=no, viewport-fit=cover" : ", user-scalable=no";
        if (clamped == DEFAULT_PERCENT || !Double.isFinite(viewWidthDp) || viewWidthDp <= 0) {
            return "width=device-width, initial-scale=1, minimum-scale=1, maximum-scale=1" + tail;
        }
        double factor = clamped / 100.0;
        int targetWidth = Math.max(MIN_VIEWPORT_WIDTH_PX, (int) Math.round(viewWidthDp / factor));
        return String.format(Locale.ROOT,
            "width=%d, initial-scale=%.2f, minimum-scale=%.2f, maximum-scale=%.2f%s",
            targetWidth, factor, factor, factor, tail);
    }

    /**
     * 规范化页面中的 viewport meta：保留原有 viewport-fit=cover，去重多余节点，
     * 仅在实际内容变化时更新并触发 resize。
     */
    static String applyViewportScript(String content) {
        String quoted = quoteJs(content == null ? "" : content);
        return "(function(){"
            + "var next=" + quoted + ";"
            + "if(!next)return;"
            + "var list=document.querySelectorAll('meta[name=\"viewport\"]');"
            + "var hasCover=false;"
            + "for(var i=0;i<list.length;i++){"
            + "if(((list[i].getAttribute('content'))||'').indexOf('viewport-fit=cover')!==-1)hasCover=true;"
            + "}"
            + "if(hasCover&&next.indexOf('viewport-fit=')===-1)next+=', viewport-fit=cover';"
            + "var meta=list.length>0?list[list.length-1]:null;"
            + "for(var j=0;j<list.length-1;j++){"
            + "if(list[j].parentNode)list[j].parentNode.removeChild(list[j]);"
            + "}"
            + "if(!meta){"
            + "meta=document.createElement('meta');"
            + "meta.setAttribute('name','viewport');"
            + "(document.head||document.documentElement).appendChild(meta);"
            + "}"
            + "if((meta.getAttribute('content')||'')!==next){"
            + "meta.setAttribute('content',next);"
            + "window.dispatchEvent(new Event('resize'));"
            + "}"
            + "})();";
    }

    /**
     * 注入到 <head> 起点：若页面原生 viewport meta 尚未被解析，不抢插孤立节点，
     * 而是通过短期 MutationObserver 在其刚进入 DOM 时原地改写，避免双 viewport 竞争覆盖。
     */
    static String bootstrapViewportScript() {
        return "if(typeof links.pageZoomViewport==='function'){"
            + "try{"
            + "var applyVp=function(create){"
            + "var vp=links.pageZoomViewport();"
            + "if(!vp)return true;"
            + "var list=document.querySelectorAll('meta[name=\"viewport\"]');"
            + "if(list.length===0){"
            + "if(!create)return false;"
            + "var created=document.createElement('meta');"
            + "created.setAttribute('name','viewport');"
            + "created.setAttribute('content',vp);"
            + "(document.head||document.documentElement).appendChild(created);"
            + "return true;"
            + "}"
            + "var hasCover=false;"
            + "for(var i=0;i<list.length;i++){"
            + "if(((list[i].getAttribute('content'))||'').indexOf('viewport-fit=cover')!==-1)hasCover=true;"
            + "}"
            + "if(hasCover&&vp.indexOf('viewport-fit=')===-1)vp+=', viewport-fit=cover';"
            + "var target=list[list.length-1];"
            + "for(var j=0;j<list.length-1;j++){"
            + "if(list[j].parentNode)list[j].parentNode.removeChild(list[j]);"
            + "}"
            + "if((target.getAttribute('content')||'')!==vp)target.setAttribute('content',vp);"
            + "return true;"
            + "};"
            + "if(!applyVp(false)){"
            + "var vpDone=false;"
            + "var vpObs=typeof MutationObserver==='function'?new MutationObserver(function(){"
            + "if(!vpDone&&applyVp(false)){vpDone=true;vpObs.disconnect();}"
            + "}):null;"
            + "if(vpObs&&document.documentElement)vpObs.observe(document.documentElement,{childList:true,subtree:true});"
            + "document.addEventListener('DOMContentLoaded',function(){"
            + "if(vpObs)vpObs.disconnect();"
            + "if(!vpDone){vpDone=true;applyVp(true);}"
            + "},{once:true});"
            + "}"
            + "}catch(_){}"
            + "}";
    }

    private static String quoteJs(String value) {
        StringBuilder out = new StringBuilder(value.length() + 2);
        out.append('\'');
        for (int i = 0; i < value.length(); i++) {
            char c = value.charAt(i);
            if (c == '\\' || c == '\'') out.append('\\').append(c);
            else if (c == '\n') out.append("\\n");
            else if (c == '\r') out.append("\\r");
            else out.append(c);
        }
        out.append('\'');
        return out.toString();
    }
}

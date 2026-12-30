import Foundation

enum RemotePageZoom {
    struct SafeAreaInsets: Equatable {
        var top: Double = 0
        var right: Double = 0
        var bottom: Double = 0
        var left: Double = 0
    }

    static let minPercent = 70
    static let maxPercent = 150
    static let defaultPercent = 100
    static let scriptPrefix = "/*weq-page-zoom*/"
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    static func clamped(_ value: Int) -> Int {
        min(maxPercent, max(minPercent, value))
    }

    static func scale(for percent: Int) -> Double {
        Double(clamped(percent)) / 100.0
    }

    static func toCss(_ nativeValue: Double, percent: Int) -> Double {
        guard nativeValue.isFinite, nativeValue > 0 else { return 0 }
        return nativeValue / scale(for: percent)
    }

    static func label(for percent: Int) -> String {
        "\(clamped(percent))%"
    }

    /// iOS 端不使用会与移动端 viewport 冲突的 `WKWebView.pageZoom`，
    /// 而是通过唯一 `<meta name="viewport">` 固定缩放倍率；
    /// 非 100% 时不写死 `width`，由 WebKit `ViewportConfiguration` 按视图尺寸 / 倍率自适应计算布局视口。
    static func viewportContent(for percent: Int, cover: Bool = true) -> String {
        let clamped = Self.clamped(percent)
        let tail = cover ? ", user-scalable=no, viewport-fit=cover" : ", user-scalable=no"
        if clamped == defaultPercent {
            return "width=device-width, initial-scale=1, minimum-scale=1, maximum-scale=1\(tail)"
        }
        let factor = formatNumber(scale(for: clamped))
        return "initial-scale=\(factor), minimum-scale=\(factor), maximum-scale=\(factor)\(tail)"
    }

    static func documentScript(percent: Int, safeAreaInsets: SafeAreaInsets? = nil) -> String {
        let clamped = Self.clamped(percent)
        let factor = formatNumber(scale(for: clamped))
        let viewport = quoteJs(viewportContent(for: clamped, cover: true))
        let safeBody: String
        if clamped == defaultPercent {
            safeBody =
                "root.style.removeProperty('--weq-safe-top');" +
                "root.style.removeProperty('--weq-safe-right');" +
                "root.style.removeProperty('--weq-safe-bottom');" +
                "root.style.removeProperty('--weq-safe-left');"
        } else if let insets = safeAreaInsets {
            let top = formatCssPx(toCss(insets.top, percent: clamped))
            let right = formatCssPx(toCss(insets.right, percent: clamped))
            let bottom = formatCssPx(toCss(insets.bottom, percent: clamped))
            let left = formatCssPx(toCss(insets.left, percent: clamped))
            safeBody =
                "root.style.setProperty('--weq-safe-top','\(top)');" +
                "root.style.setProperty('--weq-safe-right','\(right)');" +
                "root.style.setProperty('--weq-safe-bottom','\(bottom)');" +
                "root.style.setProperty('--weq-safe-left','\(left)');"
        } else {
            safeBody = ""
        }
        return "\(scriptPrefix)(function(){" +
            "if(typeof window.__weqRemotePageZoomCleanup==='function'){" +
            "try{window.__weqRemotePageZoomCleanup();}catch(_){}" +
            "}" +
            "var gen=(window.__weqRemotePageZoomGen||0)+1;" +
            "window.__weqRemotePageZoomGen=gen;" +
            "window.weqRemotePageZoom=\(factor);" +
            "var applySafe=function(){" +
            "var root=document.documentElement;" +
            "if(!root)return;" +
            safeBody +
            "};" +
            "applySafe();" +
            "var vp=\(viewport);" +
            "var applyVp=function(create,notify){" +
            "var list=document.querySelectorAll('meta[name=\"viewport\"]');" +
            "if(list.length===0){" +
            "if(!create)return false;" +
            "var parent=document.head||document.documentElement;" +
            "if(!parent)return false;" +
            "var created=document.createElement('meta');" +
            "created.setAttribute('name','viewport');" +
            "created.setAttribute('content',vp);" +
            "parent.appendChild(created);" +
            "if(notify)window.dispatchEvent(new Event('resize'));" +
            "return true;" +
            "}" +
            "var target=list[list.length-1];" +
            "for(var j=0;j<list.length-1;j++){" +
            "if(list[j].parentNode)list[j].parentNode.removeChild(list[j]);" +
            "}" +
            "if((target.getAttribute('content')||'')!==vp){" +
            "target.setAttribute('content',vp);" +
            "if(notify)window.dispatchEvent(new Event('resize'));" +
            "}" +
            "return true;" +
            "};" +
            "if(document.readyState==='loading'){" +
            "if(!applyVp(false,false)){" +
            "var done=false;" +
            "var obs=null;" +
            "var onReady=function(){" +
            "if(window.__weqRemotePageZoomGen!==gen)return;" +
            "cleanup();" +
            "applySafe();" +
            "if(!done){done=true;applyVp(true,true);}" +
            "};" +
            "var cleanup=function(){" +
            "if(obs){try{obs.disconnect();}catch(_){}obs=null;}" +
            "document.removeEventListener('DOMContentLoaded',onReady);" +
            "if(window.__weqRemotePageZoomCleanup===cleanup)window.__weqRemotePageZoomCleanup=null;" +
            "};" +
            "window.__weqRemotePageZoomCleanup=cleanup;" +
            "if(typeof MutationObserver==='function'){" +
            "obs=new MutationObserver(function(){" +
            "if(window.__weqRemotePageZoomGen!==gen){cleanup();return;}" +
            "applySafe();" +
            "if(!done&&applyVp(false,false)){done=true;cleanup();}" +
            "});" +
            "obs.observe(document,{childList:true,subtree:true});" +
            "}" +
            "document.addEventListener('DOMContentLoaded',onReady,{once:true});" +
            "}" +
            "}else{" +
            "applyVp(true,true);" +
            "}" +
            "})();"
    }

    private static func formatNumber(_ value: Double) -> String {
        String(format: "%.2f", locale: posixLocale, value)
    }

    private static func formatCssPx(_ value: Double) -> String {
        guard value.isFinite, value > 0 else { return "0px" }
        return "\(formatNumber(value))px"
    }

    private static func quoteJs(_ value: String) -> String {
        var out = "'"
        for ch in value {
            switch ch {
            case "\\", "'":
                out.append("\\")
                out.append(ch)
            case "\n":
                out.append("\\n")
            case "\r":
                out.append("\\r")
            default:
                out.append(ch)
            }
        }
        out.append("'")
        return out
    }
}

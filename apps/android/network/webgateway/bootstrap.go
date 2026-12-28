package webgateway

import (
	"bytes"
	"compress/gzip"
	"io"
	"net/http"
	"regexp"
	"strconv"
	"strings"
)

const bootstrapPath = "/_weq-remote-local/bootstrap.js"
const bootstrapScriptTag = `<script src="` + bootstrapPath + `"></script>`
const maxBootstrapHTMLBytes = 2 << 20
const maxBootstrapDecodedBytes = 4 << 20

var headTagPattern = regexp.MustCompile(`(?i)<head(?:\s[^>]*)?>`)

// SetBootstrapScript 启用本机首帧脚本注入（主要供 Android 在文档解析起点预置原生桥，iOS 继续使用 WKUserScript）。
func (g *Gateway) SetBootstrapScript(script string) {
	if g == nil {
		return
	}
	g.bootstrapScript.Store(script)
}

func (g *Gateway) bootstrap() string {
	value, _ := g.bootstrapScript.Load().(string)
	return value
}

func (g *Gateway) serveBootstrap(w http.ResponseWriter, r *http.Request) bool {
	if r.URL.Path != bootstrapPath || (r.Method != http.MethodGet && r.Method != http.MethodHead) {
		return false
	}
	script := g.bootstrap()
	if script == "" {
		return false
	}
	g.secure(w.Header())
	w.Header().Set("Content-Type", "text/javascript; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Server-Timing", `weq-remote-source;desc="cache"`)
	if r.Method != http.MethodHead {
		_, _ = io.WriteString(w, script)
	}
	return true
}

func injectBootstrapHTML(body []byte) ([]byte, bool) {
	if len(body) == 0 || bytes.Contains(body, []byte(bootstrapPath)) {
		return body, false
	}
	loc := headTagPattern.FindIndex(body)
	if loc == nil {
		return body, false
	}
	updated := make([]byte, 0, len(body)+len(bootstrapScriptTag))
	updated = append(updated, body[:loc[1]]...)
	updated = append(updated, bootstrapScriptTag...)
	updated = append(updated, body[loc[1]:]...)
	return updated, true
}

type readCloser struct {
	io.Reader
	io.Closer
}

func (g *Gateway) injectBootstrapResponse(response *http.Response) {
	if response == nil || g.bootstrap() == "" || response.StatusCode != http.StatusOK || response.Body == nil {
		return
	}
	if response.Request == nil || response.Request.Method != http.MethodGet || response.Request.URL.Path == accountEntryPath {
		return
	}
	contentType := strings.ToLower(response.Header.Get("Content-Type"))
	if !strings.HasPrefix(contentType, "text/html") {
		return
	}
	encoding := strings.ToLower(strings.TrimSpace(response.Header.Get("Content-Encoding")))
	if encoding != "" && encoding != "identity" && encoding != "gzip" {
		return
	}
	orig := response.Body
	raw, err := io.ReadAll(io.LimitReader(orig, maxBootstrapHTMLBytes+1))
	if err != nil || len(raw) > maxBootstrapHTMLBytes {
		response.Body = readCloser{
			Reader: io.MultiReader(bytes.NewReader(raw), orig),
			Closer: orig,
		}
		return
	}
	_ = orig.Close()

	plain := raw
	if encoding == "gzip" {
		reader, err := gzip.NewReader(bytes.NewReader(raw))
		if err != nil {
			response.Body = io.NopCloser(bytes.NewReader(raw))
			return
		}
		decoded, err := io.ReadAll(io.LimitReader(reader, maxBootstrapDecodedBytes+1))
		closeErr := reader.Close()
		if err != nil || closeErr != nil || len(decoded) > maxBootstrapDecodedBytes {
			response.Body = io.NopCloser(bytes.NewReader(raw))
			return
		}
		plain = decoded
	}

	updated, ok := injectBootstrapHTML(plain)
	if !ok {
		response.Body = io.NopCloser(bytes.NewReader(raw))
		return
	}
	response.Body = io.NopCloser(bytes.NewReader(updated))
	response.ContentLength = int64(len(updated))
	response.TransferEncoding = nil
	response.Header.Del("Transfer-Encoding")
	response.Header.Del("Content-Encoding")
	response.Header.Del("ETag")
	response.Header.Set("Content-Length", strconv.Itoa(len(updated)))
}

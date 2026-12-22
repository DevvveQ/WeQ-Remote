package webgateway

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

type directFixture func(*http.Request) *http.Response

func (f directFixture) RoundTrip(r *http.Request) (*http.Response, error) { return f(r), nil }
func fixtureResponse(status int, kind, data string) *http.Response {
	return &http.Response{StatusCode: status, Header: http.Header{"Content-Type": {kind}}, ContentLength: int64(len(data)), Body: io.NopCloser(strings.NewReader(data))}
}

const fileFixture = "https://hkc-download.ftn.qq.com/ftn_handler/abcd/?fname=fixture"
const videoFixture = "https://multimedia.nt.qq.com.cn/download?fileid=fixture&rkey=fixture"

func TestDirectRangeAndFallback(t *testing.T) {
	for _, code := range []int{206, 302, 403, 200} {
		calls := 0
		base := directFixture(func(r *http.Request) *http.Response {
			calls++
			if r.Header.Get("X-WeQ-Direct") == "" {
				return fixtureResponse(200, "video/mp4", "fallback")
			}
			res := fixtureResponse(200, directType, `{"kind":"video","url":"`+videoFixture+`"}`)
			res.Header.Set("X-WeQ-Cache-Scope", "fixture")
			return res
		})
		cdn := directFixture(func(r *http.Request) *http.Response {
			if r.Header.Get("Range") != "bytes=16-19" || len(r.Header) != 1 || r.URL.String() != videoFixture {
				t.Fatal("unexpected CDN request")
			}
			res := fixtureResponse(code, "application/octet-stream", "data")
			res.Header.Set("Content-Range", "bytes 16-19/42")
			res.Header.Set("Set-Cookie", "fixture")
			return res
		})
		req := httptest.NewRequest("GET", "/_media/video", nil)
		req.Header.Set("Range", "bytes=16-19")
		req.Header.Set("Cookie", "private")
		req.Header.Set("Authorization", "private")
		res, err := (directTransport{base, cdn}).RoundTrip(req)
		if err != nil {
			t.Fatal(err)
		}
		b, _ := io.ReadAll(res.Body)
		res.Body.Close()
		if code == 206 {
			if calls != 1 || string(b) != "data" || res.Header.Get("Set-Cookie") != "" || res.Header.Get("X-WeQ-Cache-Scope") != "fixture" || res.StatusCode != 206 {
				t.Fatal("range lost")
			}
		} else if calls != 2 || string(b) != "fallback" {
			t.Fatal("expected one host fallback")
		}
	}
}
func TestDirectRejectInvalid(t *testing.T) {
	for _, raw := range []string{"http://ftn.qq.com/ftn_handler/abcd/", "https://x.ftn.qq.com.invalid/ftn_handler/abcd/", "https://ftn.qq.com:123/ftn_handler/abcd/", "https://x@ftn.qq.com/ftn_handler/abcd/", "https://ftn.qq.com/other"} {
		if (directSource{Kind: "file", URL: raw}).allowed() {
			t.Fatal(raw)
		}
	}
	for _, src := range []directSource{{URL: videoFixture, Kind: "video"}, {URL: videoFixture, Kind: "image"}, {URL: fileFixture, Kind: "file", Size: 8}} {
		if _, err := src.fetch(t.Context(), "", directFixture(func(*http.Request) *http.Response { return fixtureResponse(200, "application/octet-stream", "x") })); err == nil {
			t.Fatal("invalid body")
		}
	}
}
func TestDirectDiskSaveAndCancel(t *testing.T) {
	g := &Gateway{origin: "http://127.0.0.1:12345", routeDone: make(chan struct{})}
	data := "\x89PNG\r\n\x1a\n" + strings.Repeat("x", 3<<20)
	cdn := directFixture(func(r *http.Request) *http.Response { return fixtureResponse(200, "image/png", data) })
	for _, method := range []string{"DELETE", "GET"} {
		raw, _ := json.Marshal(directSource{Kind: "image", URL: videoFixture, Name: "../测试.jpg"})
		req := httptest.NewRequest("POST", directPath, bytes.NewReader(raw))
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Origin", g.origin)
		w := httptest.NewRecorder()
		g.serveDirect(w, req, cdn)
		var result struct{ ID, Name string }
		if json.Unmarshal(w.Body.Bytes(), &result) != nil || result.Name != "测试.png" {
			t.Fatal(w.Code, w.Body.String())
		}
		url := directPath + "/" + result.ID
		w = httptest.NewRecorder()
		g.serveDirect(w, httptest.NewRequest(method, url, nil), cdn)
		if method == "GET" && w.Body.String() != data || method == "DELETE" && w.Code != 204 {
			t.Fatal(method, w.Code, w.Body.Len())
		}
		w = httptest.NewRecorder()
		g.serveDirect(w, httptest.NewRequest("GET", url, nil), cdn)
		if w.Code != 404 || len(g.directFiles) != 0 {
			t.Fatal("not released")
		}
	}
}

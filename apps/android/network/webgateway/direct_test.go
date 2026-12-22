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
const c2cFileFixture = "https://grouptalk.c2c.qq.com/qqdownloadftnv5?ver=1&openid=fixture&rkey=fixture%2B1&isthumb=0"
const videoFixture = "https://multimedia.nt.qq.com.cn/download?fileid=fixture&rkey=fixture"
const flashPicFixture = "https://c2cpicdw.qpic.cn/offpic_new//1707889225-1108524972-91CFB712BCDAB31C397F4CB5F226B718/0"
const albumImageFixture = "https://qungz.photo.store.qq.com/qun-qungz/album/id!!/400?ek=1"
const albumVideoFixture = "https://groupvideo.photo.qq.com/1071_fixture.f5020.mp4?dis_k=1&dis_t=2"
const silkFixture = "\x02#!SILK_V3\x00\x00fixture-silk-payload"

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

func TestDirectBatch2PreviewAndValidation(t *testing.T) {
	// HEAD advertises version 2 while keeping X-WeQ-Direct: 1.
	g := &Gateway{origin: "http://127.0.0.1:12345", routeDone: make(chan struct{})}
	w := httptest.NewRecorder()
	g.serveDirect(w, httptest.NewRequest("HEAD", directPath, nil), nil)
	if w.Code != 204 || w.Header().Get("X-WeQ-Direct") != "1" || w.Header().Get("X-WeQ-Direct-Version") != "2" {
		t.Fatal("unexpected capability headers", w.Code, w.Header())
	}

	// Flashpic keeps double slash and never emits cache scope.
	png := "\x89PNG\r\n\x1a\n" + strings.Repeat("p", 32)
	flashRes, err := (directTransport{
		base: directFixture(func(r *http.Request) *http.Response {
			if r.Header.Get("X-WeQ-Direct") != "1" {
				t.Fatal("flashpic missing direct header")
			}
			res := fixtureResponse(200, directType, `{"kind":"image","url":"`+flashPicFixture+`"}`)
			res.Header.Set("X-WeQ-Cache-Scope", "should-strip")
			return res
		}),
		cdn: directFixture(func(r *http.Request) *http.Response {
			if r.URL.Path != "/offpic_new//1707889225-1108524972-91CFB712BCDAB31C397F4CB5F226B718/0" {
				t.Fatalf("double slash lost: %q", r.URL.Path)
			}
			return fixtureResponse(200, "image/png", png)
		}),
	}).RoundTrip(httptest.NewRequest("GET", "/_media/flashpic?token=x&spec=0", nil))
	if err != nil || flashRes.StatusCode != 200 || flashRes.Header.Get("X-WeQ-Cache-Scope") != "" || flashRes.Header.Get("Cache-Control") != "private, no-store" {
		t.Fatal("flashpic response invalid", err, flashRes)
	}
	flashRes.Body.Close()

	// Album image and ranged album video both negotiate; video advertises Accept-Ranges.
	imgRes, err := (directTransport{
		base: directFixture(func(r *http.Request) *http.Response {
			return fixtureResponse(200, directType, `{"kind":"image","url":"`+albumImageFixture+`"}`)
		}),
		cdn: directFixture(func(r *http.Request) *http.Response {
			if r.URL.String() != albumImageFixture || len(r.Header) != 0 {
				t.Fatal("unexpected album image request", r.URL, r.Header)
			}
			return fixtureResponse(200, "image/png", png)
		}),
	}).RoundTrip(httptest.NewRequest("GET", "/_media/album?src=x", nil))
	if err != nil || imgRes.StatusCode != 200 || imgRes.Header.Get("Content-Type") != "image/png" {
		t.Fatal("album image failed", err, imgRes)
	}
	imgRes.Body.Close()

	mp4Head := "\x00\x00\x00\x1cftypisom\x00\x00\x00\x01"
	vidReq := httptest.NewRequest("GET", "/_media/album?src=v&kind=video", nil)
	vidReq.Header.Set("Range", "bytes=0-15")
	vidRes, err := (directTransport{
		base: directFixture(func(r *http.Request) *http.Response {
			return fixtureResponse(200, directType, `{"kind":"video","url":"`+albumVideoFixture+`"}`)
		}),
		cdn: directFixture(func(r *http.Request) *http.Response {
			res := fixtureResponse(206, "video/mp4", mp4Head)
			res.Header.Set("Content-Range", "bytes 0-15/100")
			return res
		}),
	}).RoundTrip(vidReq)
	if err != nil || vidRes.StatusCode != 206 || vidRes.Header.Get("Accept-Ranges") != "bytes" {
		t.Fatal("album video range failed", err, vidRes)
	}
	vidRes.Body.Close()

	// Normal WAV ptt never negotiates; format=raw accepts SILK even with audio/mp3 upstream Content-Type.
	wavRes, err := (directTransport{
		base: directFixture(func(r *http.Request) *http.Response {
			if r.Header.Get("X-WeQ-Direct") != "" {
				t.Fatal("normal ptt should not negotiate")
			}
			return fixtureResponse(200, "audio/wav", "RIFF")
		}),
	}).RoundTrip(httptest.NewRequest("GET", "/_media/ptt?t=1", nil))
	if err != nil || wavRes.StatusCode != 200 {
		t.Fatal("normal ptt failed", err, wavRes)
	}
	wavRes.Body.Close()

	rawVoiceRes, err := (directTransport{
		base: directFixture(func(r *http.Request) *http.Response {
			if r.Header.Get("X-WeQ-Direct") != "1" {
				t.Fatal("raw ptt missing direct header")
			}
			return fixtureResponse(200, directType, `{"kind":"voice","url":"`+videoFixture+`"}`)
		}),
		cdn: directFixture(func(r *http.Request) *http.Response {
			return fixtureResponse(200, "audio/mp3", silkFixture)
		}),
	}).RoundTrip(httptest.NewRequest("GET", "/_media/ptt?t=1&format=raw", nil))
	if err != nil || rawVoiceRes.StatusCode != 200 || rawVoiceRes.Header.Get("Content-Type") != "application/octet-stream" {
		t.Fatal("raw ptt failed", err, rawVoiceRes)
	}
	rawVoiceRes.Body.Close()

	// Allowed/rejected matrix for batch 2 URLs.
	for _, src := range []directSource{
		{Kind: "image", URL: flashPicFixture},
		{Kind: "image", URL: "https://c2cpicdw.qpic.cn/offpic_new//1-2-0123456789abcdef0123456789abcdef/198"},
		{Kind: "image", URL: "https://c2cpicdw.qpic.cn/offpic_new//1-2-0123456789abcdef0123456789abcdef/720"},
		{Kind: "image", URL: "https://photogzmaz.photo.store.qq.com/psc?ek=1"},
		{Kind: "image", URL: "https://gdynamic.qpic.cn/gdynamic/abc/628"},
		{Kind: "image", URL: "https://m.qpic.cn/psc?ek=1"},
		{Kind: "video", URL: "https://photovideo.photo.qq.com/clip.f0.mp4?dis_k=1"},
		{Kind: "voice", URL: videoFixture},
		{Kind: "file", URL: c2cFileFixture},
	} {
		if !src.allowed() {
			t.Fatalf("expected allowed: %+v", src)
		}
	}
	for _, src := range []directSource{
		{Kind: "image", URL: "https://c2cpicdw.qpic.cn/offpic_new/1-2-0123456789abcdef0123456789abcdef/198"},
		{Kind: "image", URL: "https://c2cpicdw.qpic.cn/offpic_new//1-2-0123456789abcdef0123456789abcdef/999"},
		{Kind: "image", URL: "https://c2cpicdw.qpic.cn/offpic_new//1-2-0123456789abcdef0123456789abcdef/0?x=1"},
		{Kind: "image", URL: "http://photogzmaz.photo.store.qq.com/psc?ek=1"},
		{Kind: "image", URL: "https://qungz.photo.store.qq.com/qun-qungz/a%2Fb/400?ek=1"},
		{Kind: "image", URL: "https://groupvideo.photo.qq.com/clip.mp4"},
		{Kind: "video", URL: "https://qungz.photo.store.qq.com/qun-qungz/a/400"},
		{Kind: "voice", URL: c2cFileFixture},
		{Kind: "file", URL: "https://27.44.121.232/qqdownloadftnv5?rkey=1&isthumb=0"},
		{Kind: "file", URL: "http://grouptalk.c2c.qq.com/qqdownloadftnv5?rkey=1&isthumb=0"},
		{Kind: "file", URL: "https://grouptalk.c2c.qq.com:8443/qqdownloadftnv5?rkey=1&isthumb=0"},
		{Kind: "file", URL: "https://grouptalk.c2c.qq.com/asn.com/qqdownloadftnv5?rkey=1&isthumb=0"},
		{Kind: "file", URL: "https://grouptalk.c2c.qq.com/qqdownloadftnv5?rkey=1"},
	} {
		if src.allowed() {
			t.Fatalf("expected rejected: %+v", src)
		}
	}
	// Reject non-SILK voice payload, accept 0x03 flag and bare #!SILK_V3.
	if _, err := (directSource{URL: videoFixture, Kind: "voice"}).fetch(t.Context(), "", directFixture(func(*http.Request) *http.Response {
		return fixtureResponse(200, "audio/mp3", "ID3fake-mp3")
	})); err == nil {
		t.Fatal("non-SILK should be rejected")
	}
	for _, sample := range []string{silkFixture, "\x03#!SILK_V3payload", "#!SILK_V3payload"} {
		r, err := (directSource{URL: videoFixture, Kind: "voice"}).fetch(t.Context(), "", directFixture(func(*http.Request) *http.Response {
			return fixtureResponse(200, "audio/mp3", sample)
		}))
		if err != nil {
			t.Fatalf("SILK variant failed: %v", err)
		}
		r.Body.Close()
	}
}

func TestDirectVoiceDiskSaveName(t *testing.T) {
	g := &Gateway{origin: "http://127.0.0.1:12345", routeDone: make(chan struct{})}
	cdn := directFixture(func(r *http.Request) *http.Response { return fixtureResponse(200, "audio/mp3", silkFixture) })
	for _, tc := range []struct{ in, want string }{
		{"clip.amr", "clip.amr"},
		{"clip.silk", "clip.silk"},
		{"clip.wav", "clip.amr"},
		{"clip", "clip.amr"},
	} {
		raw, _ := json.Marshal(directSource{Kind: "voice", URL: videoFixture, Name: tc.in})
		req := httptest.NewRequest("POST", directPath, bytes.NewReader(raw))
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Origin", g.origin)
		w := httptest.NewRecorder()
		g.serveDirect(w, req, cdn)
		var result struct{ ID, Name string }
		if json.Unmarshal(w.Body.Bytes(), &result) != nil || result.Name != tc.want {
			t.Fatalf("%s: got %d %s", tc.in, w.Code, w.Body.String())
		}
		del := httptest.NewRecorder()
		g.serveDirect(del, httptest.NewRequest("DELETE", directPath+"/"+result.ID, nil), cdn)
		if del.Code != 204 {
			t.Fatal("cleanup failed", del.Code)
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

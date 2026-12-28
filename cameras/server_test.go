package main

import (
	"bytes"
	"context"
	"errors"
	"image"
	"image/jpeg"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"
)

func jpegOf(w, h int) []byte {
	var b bytes.Buffer
	_ = jpeg.Encode(&b, image.NewGray(image.Rect(0, 0, w, h)), nil)
	return b.Bytes()
}

type fakeStreamer struct {
	fail   atomic.Bool
	noLow  atomic.Bool // the camera has no small stream
	offers []string
}

func (f *fakeStreamer) Still(_ context.Context, stream string) ([]byte, error) {
	if f.fail.Load() {
		return nil, errors.New("offline")
	}
	if f.noLow.Load() && strings.HasSuffix(stream, "_low") {
		return nil, errors.New("no such stream")
	}
	if strings.HasSuffix(stream, "_high") {
		return jpegOf(256, 192), nil
	}
	return jpegOf(64, 48), nil
}

func (f *fakeStreamer) KeepWarm(context.Context, string) error { return nil }

func (f *fakeStreamer) Offer(_ context.Context, stream, sdp string) (string, error) {
	if f.fail.Load() {
		return "", errors.New("rtsp://viewer:secret@nvr.test: offline")
	}
	f.offers = append(f.offers, stream+" "+sdp)
	return "answer", nil
}

func newTestServer(t *testing.T) (*fakeStreamer, *Stills, func(method, path, body string) *httptest.ResponseRecorder) {
	t.Helper()
	f := &fakeStreamer{}
	o := validOptions()
	stills := NewStills(f, o.Cameras)
	a := newTestAuth(o.AppPassword)
	h := NewServer(o, a, stills, f)
	cookies := login(a, o.AppPassword).Cookies()
	return f, stills, func(method, path, body string) *httptest.ResponseRecorder {
		r := httptest.NewRequest(method, path, strings.NewReader(body))
		r.AddCookie(cookies[0])
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		return w
	}
}

func TestEverythingButThePageNeedsLogin(t *testing.T) {
	o := validOptions()
	f := &fakeStreamer{}
	h := NewServer(o, newTestAuth(o.AppPassword), NewStills(f, o.Cameras), f)
	for path, want := range map[string]int{
		"GET /": 200, "GET /app.js": 200,
		"GET /api/cameras": 401, "GET /api/cameras/1/still": 401, "POST /api/cameras/1/webrtc?quality=low": 401,
	} {
		method, url, _ := strings.Cut(path, " ")
		w := httptest.NewRecorder()
		h.ServeHTTP(w, httptest.NewRequest(method, url, nil))
		if w.Code != want {
			t.Errorf("%s: got %d, want %d", path, w.Code, want)
		}
	}
}

func TestCameraListLearnsTrueShape(t *testing.T) {
	_, stills, do := newTestServer(t)
	if body := do("GET", "/api/cameras", "").Body.String(); !strings.Contains(body, `"aspect":1.7777`) {
		t.Fatalf("want 16:9 until known: %s", body)
	}
	stills.Refresh(context.Background(), 1)
	body := do("GET", "/api/cameras", "").Body.String()
	if !strings.Contains(body, `{"id":1,"name":"Drive","aspect":1.3333`) {
		t.Fatalf("shape not learned: %s", body)
	}
}

func TestStillKeepsTrueAgeWhenCameraFails(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		f, stills, do := newTestServer(t)
		if w := do("GET", "/api/cameras/1/still", ""); w.Code != 404 {
			t.Fatalf("no still yet: got %d", w.Code)
		}
		stills.Refresh(context.Background(), 1)
		f.fail.Store(true)
		time.Sleep(90 * time.Second)
		stills.Refresh(context.Background(), 1)
		w := do("GET", "/api/cameras/1/still", "")
		if w.Code != 200 || w.Header().Get("X-Still-Age") != "90" || w.Header().Get("Cache-Control") != "no-store" {
			t.Fatalf("got %d %v", w.Code, w.Header())
		}
	})
}

func TestStillFallsBackToFullQuality(t *testing.T) {
	f, stills, do := newTestServer(t)
	f.noLow.Store(true)
	if err := stills.Refresh(context.Background(), 1); err != nil {
		t.Fatal(err)
	}
	if w := do("GET", "/api/cameras/1/still", ""); w.Code != 200 {
		t.Fatalf("got %d", w.Code)
	}
}

func TestRetriesQuicklyUntilTheCameraAnswers(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		f, stills, do := newTestServer(t)
		f.fail.Store(true)
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		stills.Run(ctx)
		time.Sleep(10 * time.Second)
		f.fail.Store(false)
		time.Sleep(4 * time.Second)
		if w := do("GET", "/api/cameras/1/still", ""); w.Code != 200 {
			t.Fatalf("still missing 4s after the camera came back: %d", w.Code)
		}
	})
}

func TestOfferIsPassedOnlyForConfiguredCameras(t *testing.T) {
	f, _, do := newTestServer(t)
	w := do("POST", "/api/cameras/3/webrtc?quality=high", "offer")
	if got, _ := io.ReadAll(w.Body); w.Code != 200 || string(got) != "answer" {
		t.Fatalf("got %d %q", w.Code, got)
	}
	if len(f.offers) != 1 || f.offers[0] != "cam3_high offer" {
		t.Fatalf("unexpected offers %v", f.offers)
	}
	for path, want := range map[string]int{
		"/api/cameras/2/webrtc?quality=low":         http.StatusNotFound,
		"/api/cameras/exec:ls/webrtc?quality=low":   http.StatusNotFound,
		"/api/cameras/1/webrtc?quality=exec:reboot": http.StatusBadRequest,
	} {
		if w := do("POST", path, "offer"); w.Code != want {
			t.Errorf("%s: got %d, want %d", path, w.Code, want)
		}
	}
	if w := do("POST", "/api/cameras/1/webrtc?quality=low", strings.Repeat("x", 1<<20)); w.Code != http.StatusRequestEntityTooLarge {
		t.Errorf("huge offer: got %d", w.Code)
	}
	if len(f.offers) != 1 {
		t.Fatal("a rejected offer reached the streamer")
	}
}

func TestFailedOfferDoesNotRevealCredentials(t *testing.T) {
	f, _, do := newTestServer(t)
	f.fail.Store(true)
	w := do("POST", "/api/cameras/1/webrtc?quality=low", "offer")
	if w.Code != http.StatusBadGateway || strings.Contains(w.Body.String(), "secret") {
		t.Fatalf("got %d %q", w.Code, w.Body)
	}
}

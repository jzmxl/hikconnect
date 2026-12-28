package main

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func newTestAuth(password string) *Auth {
	a := NewAuth([]byte("0123456789abcdef0123456789abcdef"), password)
	a.delay = time.Millisecond
	return a
}

func login(a *Auth, password string) *http.Response {
	w := httptest.NewRecorder()
	body := strings.NewReader(`{"password":"` + password + `"}`)
	a.Login(w, httptest.NewRequest("POST", "/api/login", body))
	return w.Result()
}

func allowed(a *Auth, cookies []*http.Cookie) bool {
	h := a.Require(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {}))
	r := httptest.NewRequest("GET", "/api/cameras", nil)
	for _, c := range cookies {
		r.AddCookie(c)
	}
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	return w.Code == http.StatusOK
}

func TestLogin(t *testing.T) {
	a := newTestAuth("correct horse")
	if allowed(a, nil) {
		t.Fatal("allowed without a cookie")
	}
	if allowed(a, []*http.Cookie{{Name: cookieName, Value: "forged"}}) {
		t.Fatal("allowed with a forged cookie")
	}
	if res := login(a, "wrong"); res.StatusCode != http.StatusUnauthorized || len(res.Cookies()) != 0 {
		t.Fatalf("wrong password: %d", res.StatusCode)
	}
	res := login(a, "correct horse")
	if res.StatusCode != http.StatusNoContent || len(res.Cookies()) != 1 {
		t.Fatalf("right password: %d", res.StatusCode)
	}
	c := res.Cookies()[0]
	if !c.HttpOnly || c.SameSite != http.SameSiteStrictMode || c.MaxAge < 86400*300 {
		t.Fatalf("weak cookie: %+v", c)
	}
	if !allowed(a, res.Cookies()) {
		t.Fatal("rejected its own cookie")
	}
	if allowed(newTestAuth("a new password"), res.Cookies()) {
		t.Fatal("old cookie survived a password change")
	}
}

func TestWrongPasswordsAreThrottled(t *testing.T) {
	a := newTestAuth("correct horse")
	a.delay = 40 * time.Millisecond
	start := time.Now()
	done := make(chan struct{})
	for range 3 {
		go func() { login(a, "wrong"); done <- struct{}{} }()
	}
	for range 3 {
		<-done
	}
	if took := time.Since(start); took < 120*time.Millisecond {
		t.Fatalf("parallel guesses were not queued: %v", took)
	}
}

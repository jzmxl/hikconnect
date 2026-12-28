package main

import (
	"crypto/hmac"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"sync"
	"time"
)

const cookieName = "cameras_session"

// Auth is a single shared password. The cookie is derived from that password,
// so changing it signs every phone out.
type Auth struct {
	password [32]byte
	token    string
	delay    time.Duration
	guesses  sync.Mutex
}

func NewAuth(secret []byte, password string) *Auth {
	mac := hmac.New(sha256.New, secret)
	mac.Write([]byte("session\x00" + password))
	return &Auth{
		password: sha256.Sum256([]byte(password)),
		token:    hex.EncodeToString(mac.Sum(nil)),
		delay:    time.Second,
	}
}

func (a *Auth) Login(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Password string `json:"password"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&body); err != nil {
		http.Error(w, "bad request", http.StatusBadRequest)
		return
	}
	given := sha256.Sum256([]byte(body.Password))
	if subtle.ConstantTimeCompare(given[:], a.password[:]) != 1 {
		// One wrong guess at a time, each costing a delay.
		a.guesses.Lock()
		time.Sleep(a.delay)
		a.guesses.Unlock()
		http.Error(w, "wrong password", http.StatusUnauthorized)
		return
	}
	http.SetCookie(w, &http.Cookie{
		Name: cookieName, Value: a.token, Path: "/",
		MaxAge: 400 * 86400, HttpOnly: true, SameSite: http.SameSiteStrictMode,
	})
	w.WriteHeader(http.StatusNoContent)
}

func (a *Auth) Require(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		c, err := r.Cookie(cookieName)
		if err != nil || subtle.ConstantTimeCompare([]byte(c.Value), []byte(a.token)) != 1 {
			http.Error(w, "login needed", http.StatusUnauthorized)
			return
		}
		next.ServeHTTP(w, r)
	})
}

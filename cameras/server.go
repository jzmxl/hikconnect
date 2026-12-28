package main

import (
	"embed"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"net/http"
	"strconv"
	"time"
)

//go:embed web
var web embed.FS

const maxOffer = 64 << 10

func NewServer(o Options, auth *Auth, stills *Stills, source Streamer) http.Handler {
	known := map[string]Camera{}
	for _, c := range o.Cameras {
		known[strconv.Itoa(c.Channel)] = c
	}
	camera := func(next func(http.ResponseWriter, *http.Request, Camera)) http.Handler {
		return auth.Require(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			c, ok := known[r.PathValue("id")]
			if !ok {
				http.Error(w, "no such camera", http.StatusNotFound)
				return
			}
			next(w, r, c)
		}))
	}

	page, err := fs.Sub(web, "web")
	if err != nil {
		panic(err)
	}
	mux := http.NewServeMux()
	mux.Handle("GET /", http.FileServerFS(page))
	mux.HandleFunc("POST /api/login", auth.Login)

	mux.Handle("GET /api/cameras", auth.Require(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		type item struct {
			ID     int     `json:"id"`
			Name   string  `json:"name"`
			Aspect float64 `json:"aspect"`
		}
		items := []item{}
		for _, c := range o.Cameras {
			items = append(items, item{c.Channel, c.Label(), stills.Aspect(c.Channel)})
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(items)
	})))

	mux.Handle("GET /api/cameras/{id}/still", camera(func(w http.ResponseWriter, _ *http.Request, c Camera) {
		raw, taken := stills.Get(c.Channel)
		if raw == nil {
			http.Error(w, "no still yet", http.StatusNotFound)
			return
		}
		w.Header().Set("Content-Type", "image/jpeg")
		w.Header().Set("X-Still-Age", strconv.Itoa(int(time.Since(taken).Seconds())))
		_, _ = w.Write(raw)
	}))

	mux.Handle("POST /api/cameras/{id}/webrtc", camera(func(w http.ResponseWriter, r *http.Request, c Camera) {
		quality := r.URL.Query().Get("quality")
		if quality != low && quality != high {
			http.Error(w, "quality must be low or high", http.StatusBadRequest)
			return
		}
		offer, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxOffer))
		if err != nil {
			if _, tooBig := errors.AsType[*http.MaxBytesError](err); tooBig {
				http.Error(w, "offer too large", http.StatusRequestEntityTooLarge)
			} else {
				http.Error(w, "bad request", http.StatusBadRequest)
			}
			return
		}
		answer, err := source.Offer(r.Context(), streamName(c.Channel, quality), string(offer))
		if err != nil {
			// The cause can contain the NVR's address and login.
			http.Error(w, "the camera isn't answering", http.StatusBadGateway)
			return
		}
		w.Header().Set("Content-Type", "application/sdp")
		_, _ = io.WriteString(w, answer)
	}))

	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		h := w.Header()
		h.Set("Cache-Control", "no-store")
		h.Set("Content-Security-Policy", "default-src 'self'; img-src 'self' blob:; frame-ancestors 'none'")
		h.Set("X-Content-Type-Options", "nosniff")
		h.Set("Referrer-Policy", "no-referrer")
		mux.ServeHTTP(w, r)
	})
}

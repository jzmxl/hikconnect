package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"image"
	"image/color"
	"image/jpeg"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Frigate, watching the second camera under a name of its own. One port asks for
// no login and the other does, as Frigate's own two do. Events are fixed when it
// starts, and someone comes or goes when a test says so.

type sighting struct {
	ID       string   `json:"id"`
	Camera   string   `json:"camera"`
	Label    string   `json:"label"`
	SubLabel any      `json:"sub_label"`
	Zones    []string `json:"zones"`
	Start    float64  `json:"start_time"`
	End      any      `json:"end_time"`
	Data     any      `json:"data"`
}

var (
	frigateMu     sync.Mutex
	sightings     []sighting
	frigateLogins int
	frigateWrong  int
)

func came(ago time.Duration, camera, label string, who any, zones []string, stayed time.Duration) sighting {
	start := float64(time.Now().Add(-ago).UnixMicro()) / 1e6
	return sighting{ID: fmt.Sprintf("%.6f-abc%d", start, len(sightings)), Camera: camera, Label: label, SubLabel: who, Zones: zones,
		Start: start, End: start + stayed.Seconds(), Data: map[string]any{"score": 0.84, "type": "object"}}
}

func serveFrigate(open, locked string) {
	step := []string{"front_doorstep"}
	for _, s := range []sighting{
		came(25*time.Minute, "garden_cam", "person", nil, step, 40*time.Second),
		came(24*time.Minute+50*time.Second, "garden_cam", "dog", nil, []string{}, 5*time.Second),
		came(70*time.Minute, "garden_cam", "car", nil, []string{"garden_gate", "front_doorstep"}, 4*time.Minute),
		came(5*time.Hour, "garden_cam", "person", "Sam", step, 9*time.Second),
		came(26*time.Hour, "garden_cam", "person", nil, step, 9*time.Second),
		came(10*time.Minute, "street_right", "car", nil, []string{}, 9*time.Second),
	} {
		sightings = append(sightings, s)
	}
	http.HandleFunc("/test/visit", func(_ http.ResponseWriter, r *http.Request) {
		frigateMu.Lock()
		defer frigateMu.Unlock()
		if r.FormValue("on") == "1" {
			s := came(2*time.Second, "garden_cam", "person", nil, step, 0)
			s.End = nil
			sightings = append(sightings, s)
			return
		}
		for i := range sightings {
			if sightings[i].End == nil {
				sightings[i].End = float64(time.Now().UnixMicro()) / 1e6
			}
		}
	})
	go http.ListenAndServe(open, frigate(false))
	go http.ListenAndServe(locked, frigate(true))
}

func frigate(isLocked bool) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /api/login", func(w http.ResponseWriter, r *http.Request) {
		var body struct{ User, Password string }
		json.NewDecoder(r.Body).Decode(&body)
		frigateMu.Lock()
		defer frigateMu.Unlock()
		if body.User != "viewer" || body.Password != "frigate pass" {
			frigateWrong++
			http.Error(w, `{"message":"Login failed"}`, http.StatusUnauthorized)
			return
		}
		frigateLogins++
		http.SetCookie(w, &http.Cookie{Name: "frigate_token", Value: "good", Path: "/", HttpOnly: true})
	})
	allowed := func(handle http.HandlerFunc) http.HandlerFunc {
		return func(w http.ResponseWriter, r *http.Request) {
			if c, err := r.Cookie("frigate_token"); isLocked && (err != nil || c.Value != "good") {
				http.Error(w, `{"message":"Unauthorized"}`, http.StatusUnauthorized)
				return
			}
			handle(w, r)
		}
	}
	mux.HandleFunc("GET /api/config", allowed(func(w http.ResponseWriter, _ *http.Request) {
		fmt.Fprint(w, `{"version":"0.17","cameras":{"street_right":{"enabled":true},"garden_cam":{"enabled":true,"detect":{"fps":5}}},"mqtt":{"port":1883}}`)
	}))
	mux.HandleFunc("GET /api/events", allowed(func(w http.ResponseWriter, r *http.Request) {
		number := func(name string, otherwise float64) float64 {
			if n, err := strconv.ParseFloat(r.FormValue(name), 64); err == nil {
				return n
			}
			return otherwise
		}
		frigateMu.Lock()
		defer frigateMu.Unlock()
		found := []sighting{}
		for _, s := range sightings {
			if slices.Contains(strings.Split(r.FormValue("cameras"), ","), s.Camera) && s.Start > number("after", 0) && s.Start < number("before", 1e12) {
				found = append(found, s)
			}
		}
		slices.SortFunc(found, func(a, b sighting) int { return int(b.Start - a.Start) })
		json.NewEncoder(w).Encode(found[:min(len(found), int(number("limit", 100)))])
	}))
	mux.HandleFunc("GET /api/events/{id}/thumbnail.jpg", allowed(func(w http.ResponseWriter, r *http.Request) {
		frigateMu.Lock()
		defer frigateMu.Unlock()
		for i, s := range sightings {
			if s.ID == r.PathValue("id") {
				w.Header().Set("Content-Type", "image/jpeg")
				w.Write(portrait(i))
				return
			}
		}
		http.NotFound(w, r)
	}))
	return mux
}

// portrait draws someone, in a colour of their own.
func portrait(i int) []byte {
	coats := []color.RGBA{{220, 70, 60, 255}, {150, 100, 50, 255}, {60, 120, 220, 255}, {60, 170, 90, 255}, {200, 160, 40, 255}, {150, 80, 190, 255}}
	const size = 175
	picture := image.NewRGBA(image.Rect(0, 0, size, size))
	for y := range size {
		for x := range size {
			dx, dy := x-size/2, y-55
			c := color.RGBA{90, 96, 104, 255}
			if dx*dx+dy*dy < 28*28 {
				c = color.RGBA{225, 185, 155, 255}
			} else if y > 85 && dx*dx < 45*45 {
				c = coats[i%len(coats)]
			}
			picture.Set(x, y, c)
		}
	}
	var out bytes.Buffer
	jpeg.Encode(&out, picture, nil)
	return out.Bytes()
}

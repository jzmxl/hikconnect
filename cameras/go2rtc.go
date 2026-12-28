package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"time"
)

const (
	low  = "low"  // the NVR's small, fast stream
	high = "high" // the NVR's full-quality stream
)

func streamName(channel int, quality string) string {
	return fmt.Sprintf("cam%d_%s", channel, quality)
}

// Go2rtcConfig returns go2rtc's settings as JSON, which is also valid YAML.
//
// go2rtc's API can run commands, so it's only reachable through a private socket.
func Go2rtcConfig(o Options, socket string) ([]byte, error) {
	streams := map[string]string{}
	for _, c := range o.Cameras {
		for quality, suffix := range map[string]string{high: "01", low: "02"} {
			u := url.URL{
				Scheme: "rtsp",
				User:   url.UserPassword(o.NVRUsername, o.NVRPassword),
				Host:   o.rtspAddress(),
				Path:   fmt.Sprintf("/Streaming/Channels/%d%s", c.Channel, suffix),
			}
			streams[streamName(c.Channel, quality)] = u.String() + "#media=video#backchannel=0"
		}
	}
	return json.MarshalIndent(map[string]any{
		"app":     map[string]any{"modules": []string{"api", "streams", "rtsp", "webrtc", "mjpeg", "ffmpeg"}},
		"log":     map[string]any{"level": "warn", "webrtc": "fatal", "mjpeg": "fatal"},
		"api":     map[string]any{"listen": "", "unix_listen": socket},
		"rtsp":    map[string]any{"listen": ""},
		"webrtc":  map[string]any{"listen": fmt.Sprintf(":%d", mediaPort), "ice_servers": []any{}},
		"streams": streams,
	}, "", "  ")
}

// Go2rtc talks to a running go2rtc over its socket.
type Go2rtc struct{ client *http.Client }

func NewGo2rtc(socket string) *Go2rtc {
	return &Go2rtc{&http.Client{Transport: &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return new(net.Dialer).DialContext(ctx, "unix", socket)
		},
	}}}
}

func (g *Go2rtc) call(ctx context.Context, method, path string, query url.Values, body string) ([]byte, error) {
	u := "http://go2rtc" + path + "?" + query.Encode()
	req, err := http.NewRequestWithContext(ctx, method, u, strings.NewReader(body))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/sdp")
	res, err := g.client.Do(req)
	if err != nil {
		return nil, err
	}
	defer res.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(res.Body, 16<<20))
	if err != nil {
		return nil, err
	}
	if res.StatusCode >= 300 {
		return nil, fmt.Errorf("go2rtc: %s: %s", res.Status, bytes.TrimSpace(raw))
	}
	return raw, nil
}

// Still returns one frame as a JPEG.
func (g *Go2rtc) Still(ctx context.Context, stream string) ([]byte, error) {
	raw, err := g.call(ctx, "GET", "/api/frame.jpeg", url.Values{"src": {stream}}, "")
	if err == nil && len(raw) == 0 {
		err = fmt.Errorf("go2rtc: empty still")
	}
	return raw, err
}

// Offer starts playback and returns the WebRTC answer.
func (g *Go2rtc) Offer(ctx context.Context, stream, sdp string) (string, error) {
	raw, err := g.call(ctx, "POST", "/api/webrtc", url.Values{"src": {stream}}, sdp)
	return string(raw), err
}

// KeepWarm holds a stream open even when nobody is watching. go2rtc reconnects
// a stream it's holding, but gives up on one that fails the first time, so this
// is called repeatedly.
func (g *Go2rtc) KeepWarm(ctx context.Context, stream string) error {
	raw, err := g.call(ctx, "GET", "/api/preload", nil, "")
	if err != nil {
		return err
	}
	var held map[string]json.RawMessage
	if err := json.Unmarshal(raw, &held); err != nil {
		return err
	}
	if _, ok := held[stream]; ok {
		return nil
	}
	_, err = g.call(ctx, "PUT", "/api/preload", url.Values{"src": {stream}, "video": {""}}, "")
	return err
}

// WaitReady blocks until go2rtc answers.
func (g *Go2rtc) WaitReady(ctx context.Context) error {
	for {
		if _, err := g.call(ctx, "GET", "/api", nil, ""); err == nil {
			return nil
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(50 * time.Millisecond):
		}
	}
}

package main

import (
	"encoding/json"
	"net/url"
	"strings"
	"testing"
)

func parseConfig(t *testing.T, o Options) map[string]any {
	t.Helper()
	raw, err := Go2rtcConfig(o, "/run/x.sock")
	if err != nil {
		t.Fatal(err)
	}
	var cfg map[string]any
	if err := json.Unmarshal(raw, &cfg); err != nil {
		t.Fatal(err)
	}
	return cfg
}

func TestConfigStreamURLs(t *testing.T) {
	streams := parseConfig(t, validOptions())["streams"].(map[string]any)
	if len(streams) != 4 {
		t.Fatalf("want 4 streams, got %v", streams)
	}
	raw, _, _ := strings.Cut(streams["cam3_low"].(string), "#")
	u, err := url.Parse(raw)
	if err != nil {
		t.Fatal(err)
	}
	if u.Host != "nvr.test:554" || u.Path != "/Streaming/Channels/302" {
		t.Fatalf("unexpected URL %s", u.Redacted())
	}
	if p, _ := u.User.Password(); p != "p@ss/w#rd:1" {
		t.Fatalf("password did not survive escaping: %q", p)
	}
	if !strings.Contains(streams["cam1_high"].(string), "/Streaming/Channels/101#") {
		t.Fatalf("unexpected URL for full quality")
	}
}

func TestConfigKeepsExplicitRTSPPort(t *testing.T) {
	o := validOptions()
	o.NVRHost = "nvr.test:10554"
	s := parseConfig(t, o)["streams"].(map[string]any)["cam1_low"].(string)
	if !strings.Contains(s, "@nvr.test:10554/") {
		t.Fatal("port was not kept")
	}
}

func TestConfigNeverListensOnTheNetworkExceptForMedia(t *testing.T) {
	cfg := parseConfig(t, validOptions())
	api := cfg["api"].(map[string]any)
	if api["listen"] != "" || api["unix_listen"] != "/run/x.sock" {
		t.Fatalf("API must only use the socket: %v", api)
	}
	if cfg["rtsp"].(map[string]any)["listen"] != "" {
		t.Fatal("RTSP server must be off")
	}
	if ice := cfg["webrtc"].(map[string]any)["ice_servers"].([]any); len(ice) != 0 {
		t.Fatal("must not contact outside servers")
	}
}

package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func validOptions() Options {
	return Options{
		NVRHost: "nvr.test", NVRUsername: "viewer", NVRPassword: "p@ss/w#rd:1",
		AppPassword: "correct horse", Port: 8480,
		Cameras: []Camera{{Name: "Drive", Channel: 1}, {Name: "Garden", Channel: 3}},
	}
}

func TestLoadOptionsReadsFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "options.json")
	raw, _ := json.Marshal(validOptions())
	if err := os.WriteFile(path, raw, 0o600); err != nil {
		t.Fatal(err)
	}
	o, err := LoadOptions(path)
	if err != nil {
		t.Fatal(err)
	}
	if o.NVRHost != "nvr.test" || len(o.Cameras) != 2 || o.Cameras[1].Channel != 3 {
		t.Fatalf("unexpected options: %+v", o)
	}
}

func TestValidateExplainsWhatIsWrong(t *testing.T) {
	cases := map[string]struct {
		change func(*Options)
		want   string
	}{
		"no host":           {func(o *Options) { o.NVRHost = " " }, "nvr_host"},
		"host with scheme":  {func(o *Options) { o.NVRHost = "http://nvr.test" }, "nvr_host"},
		"no NVR password":   {func(o *Options) { o.NVRPassword = "" }, "nvr_password"},
		"short password":    {func(o *Options) { o.AppPassword = "1234567" }, "app_password"},
		"no cameras":        {func(o *Options) { o.Cameras = nil }, "cameras"},
		"bad channel":       {func(o *Options) { o.Cameras[0].Channel = 0 }, "channel"},
		"duplicate channel": {func(o *Options) { o.Cameras[1].Channel = 1 }, "channel"},
		"media port":        {func(o *Options) { o.Port = mediaPort }, "port"},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			o := validOptions()
			c.change(&o)
			err := o.Validate()
			if err == nil || !strings.Contains(err.Error(), c.want) {
				t.Fatalf("got %v, want an error naming %q", err, c.want)
			}
			if strings.Contains(err.Error(), "1234567") {
				t.Fatal("error reveals the password")
			}
		})
	}
	if err := validOptions().Validate(); err != nil {
		t.Fatalf("valid options rejected: %v", err)
	}
}

func TestBlankCameraNameGetsADefault(t *testing.T) {
	if got := (Camera{Name: "  ", Channel: 4}).Label(); got != "Camera 4" {
		t.Fatalf("got %q", got)
	}
}

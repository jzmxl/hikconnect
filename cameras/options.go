package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"strings"
)

// mediaPort carries the video itself, over UDP or TCP.
const mediaPort = 8556

type Camera struct {
	Name    string `json:"name"`
	Channel int    `json:"channel"`
}

func (c Camera) Label() string {
	if name := strings.TrimSpace(c.Name); name != "" {
		return name
	}
	return fmt.Sprintf("Camera %d", c.Channel)
}

type Options struct {
	NVRHost     string   `json:"nvr_host"`
	NVRUsername string   `json:"nvr_username"`
	NVRPassword string   `json:"nvr_password"`
	AppPassword string   `json:"app_password"`
	Port        int      `json:"port"`
	Cameras     []Camera `json:"cameras"`
}

func LoadOptions(path string) (Options, error) {
	var o Options
	raw, err := os.ReadFile(path)
	if err != nil {
		return o, err
	}
	if err := json.Unmarshal(raw, &o); err != nil {
		return o, fmt.Errorf("%s: %w", path, err)
	}
	return o, o.Validate()
}

func (o Options) Validate() error {
	switch host := strings.TrimSpace(o.NVRHost); {
	case host == "":
		return errors.New("nvr_host: enter the NVR's address, for example 192.168.1.50")
	case strings.ContainsAny(host, "/@ "):
		return errors.New("nvr_host: enter only the address, without http:// or a path")
	case o.NVRUsername == "":
		return errors.New("nvr_username: enter the NVR username")
	case o.NVRPassword == "":
		return errors.New("nvr_password: enter the NVR password")
	case len(o.AppPassword) < 8:
		return errors.New("app_password: choose a password of at least 8 characters")
	case o.Port < 1 || o.Port > 65535 || o.Port == mediaPort:
		return fmt.Errorf("port: choose a port from 1 to 65535 other than %d", mediaPort)
	case len(o.Cameras) == 0:
		return errors.New("cameras: add at least one camera")
	}
	seen := map[int]bool{}
	for _, c := range o.Cameras {
		if c.Channel < 1 {
			return fmt.Errorf("cameras: %q needs a channel of 1 or more", c.Name)
		}
		if seen[c.Channel] {
			return fmt.Errorf("cameras: channel %d is listed twice", c.Channel)
		}
		seen[c.Channel] = true
	}
	return nil
}

// rtspAddress adds RTSP's usual port unless one was given.
func (o Options) rtspAddress() string {
	host := strings.TrimSpace(o.NVRHost)
	if _, _, err := net.SplitHostPort(host); err == nil {
		return host
	}
	return net.JoinHostPort(host, "554")
}

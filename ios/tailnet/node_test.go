package main

import (
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"strconv"
	"testing"
	"time"

	"golang.org/x/net/proxy"
	"tailscale.com/ipn"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
	"tailscale.com/tstest/integration"
	"tailscale.com/tstest/integration/testcontrol"
	"tailscale.com/types/logger"
)

// An account with nobody in it yet.
func account(t *testing.T, needsLogin bool) *testcontrol.Server {
	control := &testcontrol.Server{
		DERPMap:     integration.RunDERPAndSTUN(t, logger.Discard, "127.0.0.1"),
		DNSConfig:   &tailcfg.DNSConfig{Proxied: true},
		RequireAuth: needsLogin,
		Logf:        logger.Discard,
	}
	control.HTTPTestServer = httptest.NewUnstartedServer(control)
	control.HTTPTestServer.Start()
	t.Cleanup(control.HTTPTestServer.Close)
	return control
}

// home stands in for Home Assistant: it's in the account, and leads to an NVR that isn't.
func home(t *testing.T, control *testcontrol.Server, nvr netip.AddrPort) {
	router := &tsnet.Server{Dir: t.TempDir(), Hostname: "home", ControlURL: control.HTTPTestServer.URL, Logf: logger.Discard, UserLogf: logger.Discard, Ephemeral: true}
	t.Cleanup(func() { router.Close() })
	router.RegisterFallbackTCPHandler(func(_, to netip.AddrPort) (func(net.Conn), bool) {
		if to != nvr {
			return nil, false
		}
		return func(c net.Conn) {
			io.WriteString(c, "RTSP/1.0 200 OK")
			c.Close()
		}, true
	})
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	status, err := router.Up(ctx)
	if err != nil {
		t.Fatal(err)
	}
	// It offers its network, as the add-on does, and the account lets it.
	routes := []netip.Prefix{netip.PrefixFrom(nvr.Addr(), 24).Masked()}
	client, err := router.LocalClient()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := client.EditPrefs(ctx, &ipn.MaskedPrefs{Prefs: ipn.Prefs{AdvertiseRoutes: routes}, AdvertiseRoutesSet: true}); err != nil {
		t.Fatal(err)
	}
	control.SetSubnetRoutes(status.Self.PublicKey, routes)
}

func wait(t *testing.T, n *Node, what string, ok func(State) bool) State {
	t.Helper()
	for end := time.Now().Add(30 * time.Second); time.Now().Before(end); time.Sleep(20 * time.Millisecond) {
		if state := n.State(); ok(state) {
			return state
		}
	}
	t.Fatalf("never %s: %+v", what, n.State())
	return State{}
}

func ask(t *testing.T, n *Node, nvr netip.AddrPort, change func(port int, password string) (int, string)) (string, error) {
	t.Helper()
	port, password, err := n.Proxy()
	if err != nil {
		t.Fatal(err)
	}
	if change != nil {
		port, password = change(port, password)
	}
	socks, _ := proxy.SOCKS5("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(port)), &proxy.Auth{User: "cameras", Password: password}, nil)
	c, err := socks.Dial("tcp", nvr.String())
	if err != nil {
		return "", err
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(15 * time.Second))
	said, err := io.ReadAll(c)
	return string(said), err
}

func TestReachesAnNVRBehindAnotherDevice(t *testing.T) {
	control, nvr, dir := account(t, false), netip.MustParseAddrPort("192.168.77.10:554"), t.TempDir()
	home(t, control, nvr)
	var n Node
	defer n.Stop()
	if state := n.State(); state.State != "off" {
		t.Fatalf("%+v", state)
	}
	n.Start(dir, "cameras", control.HTTPTestServer.URL)
	state := wait(t, &n, "led home", func(s State) bool { return s.State == "running" && len(s.Routes) > 0 })
	if !state.Leads("192.168.77.10") || state.Leads("192.168.1.10") || !state.Leads("100.101.1.2") {
		t.Fatalf("%+v", state)
	}
	if said, err := ask(t, &n, nvr, nil); err != nil || said != "RTSP/1.0 200 OK" {
		t.Fatalf("%q %v", said, err)
	}
	if _, err := ask(t, &n, nvr, func(port int, _ string) (int, string) { return port, "guess" }); err == nil {
		t.Fatal("another app got in without the password")
	}

	n.Moved("lo")
	if said, err := ask(t, &n, nvr, nil); err != nil || said != "RTSP/1.0 200 OK" {
		t.Fatalf("after moving: %q %v", said, err)
	}

	// As each time the app is opened: it's someone already, and there at once.
	for range 3 {
		n.Stop()
		if state := n.State(); state.State != "off" {
			t.Fatalf("%+v", state)
		}
		began := time.Now()
		n.Start(dir, "cameras", control.HTTPTestServer.URL)
		wait(t, &n, "running", func(s State) bool { return s.State == "running" && len(s.Routes) > 0 })
		up := time.Since(began)
		if said, err := ask(t, &n, nvr, nil); err != nil || said != "RTSP/1.0 200 OK" {
			t.Fatalf("%q %v", said, err)
		}
		t.Logf("running after %v, answered after %v", up.Round(time.Millisecond), time.Since(began).Round(time.Millisecond))
	}
	if count := control.NumNodes(); count != 2 {
		t.Fatalf("%d devices in the account, and only the first time should have added one", count)
	}
}

func TestSigningIn(t *testing.T) {
	control, dir := account(t, true), t.TempDir()
	var n Node
	defer n.Stop()
	n.Start(dir, "cameras", control.HTTPTestServer.URL)
	state := wait(t, &n, "asked to sign in", func(s State) bool { return s.State == "login" && s.URL != "" })
	if !control.CompleteAuth(state.URL) {
		t.Fatalf("%q isn't where to sign in", state.URL)
	}
	if state = wait(t, &n, "running", func(s State) bool { return s.State == "running" }); state.Account == "" {
		t.Fatalf("whose account is it? %+v", state)
	}
	n.SignOut()
	n.Start(dir, "cameras", control.HTTPTestServer.URL)
	wait(t, &n, "asked again", func(s State) bool { return s.State == "login" && s.URL != "" })
}

func TestNoNetwork(t *testing.T) {
	var n Node
	n.Start(t.TempDir(), "cameras", "http://127.0.0.1:9")
	time.Sleep(time.Second)
	if state := n.State(); state.State != "starting" && state.State != "login" {
		t.Fatalf("%+v", state)
	}
	began := time.Now()
	n.Stop()
	if took := time.Since(began); took > 5*time.Second {
		t.Fatalf("stopping took %v", took)
	}
}

// For trying the app: an account where signing in only takes opening the page,
// and a home where 192.168.77.10 is the pretend NVR on this computer.
func TestPretendAccount(t *testing.T) {
	address := os.Getenv("PRETEND_ACCOUNT") // like 127.0.0.1:8099
	if address == "" {
		t.Skip("only for the app's own tests")
	}
	control := &testcontrol.Server{
		DERPMap:     integration.RunDERPAndSTUN(t, logger.Discard, "127.0.0.1"),
		DNSConfig:   &tailcfg.DNSConfig{Proxied: true},
		RequireAuth: true,
		Logf:        logger.Discard,
	}
	pages := http.NewServeMux()
	pages.Handle("/", control)
	pages.HandleFunc("/auth/", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintln(w, "Signed in:", control.CompleteAuth(r.URL.Path))
	})
	pages.HandleFunc("/open", func(w http.ResponseWriter, _ *http.Request) { fmt.Fprint(w, control.InServeMap()) })
	listener, err := net.Listen("tcp", address)
	if err != nil {
		t.Fatal(err)
	}
	control.HTTPTestServer = httptest.NewUnstartedServer(pages)
	control.HTTPTestServer.Listener.Close()
	control.HTTPTestServer.Listener = listener
	control.HTTPTestServer.Start()

	nvr := netip.MustParseAddr("192.168.77.10")
	router := &tsnet.Server{Dir: t.TempDir(), Hostname: "home", ControlURL: control.HTTPTestServer.URL, Logf: logger.Discard, UserLogf: logger.Discard}
	router.RegisterFallbackTCPHandler(func(_, to netip.AddrPort) (func(net.Conn), bool) {
		if to.Addr() != nvr {
			return nil, false
		}
		there, err := net.Dial("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(int(to.Port()))))
		if err != nil {
			return nil, true
		}
		return func(c net.Conn) {
			go func() { io.Copy(there, c); there.Close() }()
			io.Copy(c, there)
			c.Close()
		}, true
	})
	client, err := router.LocalClient()
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	for {
		status, err := client.Status(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if status.AuthURL != "" {
			control.CompleteAuth(status.AuthURL)
		}
		if status.BackendState == ipn.Running.String() {
			routes := []netip.Prefix{netip.PrefixFrom(nvr, 24).Masked()}
			if _, err := client.EditPrefs(ctx, &ipn.MaskedPrefs{Prefs: ipn.Prefs{AdvertiseRoutes: routes}, AdvertiseRoutesSet: true}); err != nil {
				t.Fatal(err)
			}
			control.SetSubnetRoutes(status.Self.PublicKey, routes)
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	fmt.Println("ready")
	select {}
}

// Package main is a Tailscale node inside the app, so that the NVR at home can be
// reached without Tailscale's own app and its VPN. Only the app's own connections
// go through it, and nothing runs while the app isn't open.
package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"net"
	"net/netip"
	"sync"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/envknob"
	"tailscale.com/ipn"
	"tailscale.com/net/netns"
	"tailscale.com/net/socks5"
	"tailscale.com/tsnet"
	"tailscale.com/types/logger"
)

// State is what the app is told, as JSON.
type State struct {
	// off, starting, login, approval, running or failed
	State string `json:"state"`
	// Where to sign in
	URL string `json:"url,omitempty"`
	// Whose it is
	Account string `json:"account,omitempty"`
	// The home networks that others in the account lead to
	Routes  []string `json:"routes,omitempty"`
	Problem string   `json:"problem,omitempty"`
}

// Node is on the account's network from Start until Stop. It remembers who it is
// in its folder, so signing in is only needed once.
type Node struct {
	mu      sync.Mutex
	server  *tsnet.Server
	client  *local.Client
	proxy   net.Listener
	problem string
}

func init() {
	envknob.SetNoLogsNoSupport() // its logs are nobody else's business
	netns.SetEnabled(false)      // the phone's own choice of network is right, as this isn't the phone's VPN
}

// Start returns at once. State says how it's going.
func (n *Node) Start(dir, name, control string) {
	n.mu.Lock()
	defer n.mu.Unlock()
	if n.server != nil {
		return
	}
	server := &tsnet.Server{Dir: dir, Hostname: name, ControlURL: control, Logf: logger.Discard, UserLogf: logger.Discard}
	n.server, n.client, n.problem = server, nil, ""
	go func() {
		client, err := server.LocalClient() // starts it
		if err == nil {
			_, err = client.EditPrefs(context.Background(), &ipn.MaskedPrefs{
				Prefs: ipn.Prefs{RouteAll: true, WantRunning: true}, RouteAllSet: true, WantRunningSet: true,
			})
		}
		n.mu.Lock()
		defer n.mu.Unlock()
		if n.server != server {
			return // stopped meanwhile
		}
		if err != nil {
			n.problem = err.Error()
			return
		}
		n.client = client
	}()
}

// Moved says that the phone went from one network to another, and what that one's called.
func (n *Node) Moved(network string) {
	use(network)
	n.mu.Lock()
	server, isUp := n.server, n.client != nil
	n.mu.Unlock()
	if !isUp {
		return
	}
	if monitor, ok := server.Sys().NetMon.GetOK(); ok {
		monitor.InjectEvent()
	}
}

// State asks the node itself, which takes no time to speak of.
func (n *Node) State() State {
	n.mu.Lock()
	server, client, problem := n.server, n.client, n.problem
	n.mu.Unlock()
	switch {
	case server == nil:
		return State{State: "off"}
	case problem != "":
		return State{State: "failed", Problem: problem}
	case client == nil:
		return State{State: "starting"}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	status, err := client.Status(ctx)
	if err != nil {
		return State{State: "starting"}
	}
	switch status.BackendState {
	case ipn.NeedsLogin.String():
		if status.AuthURL == "" {
			return State{State: "starting"} // it's still asking for one, or finding out that it needn't
		}
		return State{State: "login", URL: status.AuthURL}
	case ipn.NeedsMachineAuth.String():
		return State{State: "approval"}
	case ipn.Running.String():
		state := State{State: "running"}
		if status.Self != nil {
			state.Account = status.User[status.Self.UserID].LoginName
		}
		for _, peer := range status.Peer {
			if peer.PrimaryRoutes == nil {
				continue
			}
			for _, route := range peer.PrimaryRoutes.All() {
				if route.Bits() > 0 { // not a way to the whole internet
					state.Routes = append(state.Routes, route.String())
				}
			}
		}
		return state
	}
	return State{State: "starting"}
}

// Leads says whether an address is on one of the home networks, or in the account itself.
func (s State) Leads(address string) bool {
	ip, err := netip.ParseAddr(address)
	if err != nil {
		return true // a name, which only the network knows
	}
	for _, route := range s.Routes {
		if prefix, err := netip.ParsePrefix(route); err == nil && prefix.Contains(ip) {
			return true
		}
	}
	return netip.MustParsePrefix("100.64.0.0/10").Contains(ip)
}

// Proxy opens a way in for the app alone, as a SOCKS5 proxy on this phone with a
// password. It's a new one each time, because iOS closes them while an app sleeps.
func (n *Node) Proxy() (port int, password string, err error) {
	n.mu.Lock()
	defer n.mu.Unlock()
	if n.server == nil {
		return 0, "", errors.New("off")
	}
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return 0, "", err
	}
	if n.proxy != nil {
		n.proxy.Close()
	}
	n.proxy = listener
	secret := make([]byte, 16)
	if _, err := rand.Read(secret); err != nil {
		return 0, "", err
	}
	password = hex.EncodeToString(secret)
	socks := &socks5.Server{Logf: logger.Discard, Dialer: n.server.Dial, Username: "cameras", Password: password}
	go socks.Serve(listener)
	return listener.Addr().(*net.TCPAddr).Port, password, nil
}

// Stop leaves nothing running.
func (n *Node) Stop() {
	n.mu.Lock()
	server, proxy := n.server, n.proxy
	n.server, n.client, n.proxy, n.problem = nil, nil, nil, ""
	n.mu.Unlock()
	if proxy != nil {
		proxy.Close()
	}
	if server != nil {
		server.Close()
	}
}

// SignOut takes this phone out of the account.
func (n *Node) SignOut() {
	n.mu.Lock()
	client := n.client
	n.mu.Unlock()
	if client != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		_ = client.Logout(ctx)
		cancel()
	}
	n.Stop()
}

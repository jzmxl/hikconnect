package main

import "tailscale.com/net/netmon"

// iOS doesn't tell programs in Go which network it's using, so the app does.
func use(network string) { netmon.UpdateLastKnownDefaultRouteInterface(network) }

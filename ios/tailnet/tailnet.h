// The Tailscale node in node.go, for Swift. None of these wait, but for
// TailnetStop, TailnetSignOut and, briefly, TailnetState.

/// Its folder, what to be called in the account, and which servers to ask: "" for Tailscale's.
void TailnetStart(const char *dir, const char *name, const char *control);
/// JSON. Give it to TailnetFree, like whatever TailnetProxy returns.
char *TailnetState(void);
/// The port and the password of a SOCKS5 proxy on this phone, or NULL.
char *TailnetProxy(void);
/// The phone uses another network now, like "en0".
void TailnetMoved(const char *network);
void TailnetStop(void);
void TailnetSignOut(void);
void TailnetFree(char *text);

// Fakenvr imitates the parts of a Hikvision NVR the app uses, playing test
// patterns. It's strict on purpose: digest login, and a lockout after five
// wrong passwords.
//
// Channel 1 is ordinary. Channel 2 is 4:3 with an H.265 small stream.
// Channel 3 has no small stream. Channel 4's full stream is H.265.
//
// Recordings go back three days in half-hour clips, with nothing between three
// and two hours ago, and are in grey. The recorder's clock is two hours ahead
// of UTC but it labels its times UTC. It lists ten clips at a time and ignores
// requests for the next page. Each clip has two minutes of motion. It sends footage as fast as it's taken.
package main

import (
	"bufio"
	"crypto/md5"
	"crypto/rand"
	"embed"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/textproto"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"
)

//go:embed media
var media embed.FS

const lockAfter = 5

var (
	user     = flag.String("user", "admin", "")
	password = flag.String("password", "p@ss/w#rd:1", "")
	ahead    = flag.Int("ahead", 2, "hours its clock is ahead of UTC")

	mu       sync.Mutex
	wrong    int
	accepted int    // connections that logged in
	keyframe int    // keyframes asked for
	played   string // where the last playback began
	copies   int    // playbacks asked for without pacing
	face     bool
	shoot    bool
)

// ---- Video

type stream struct {
	h265    bool
	frames  [][][]byte // each picture is a list of NAL units
	sets    [][]byte   // parameter sets
	mu      sync.Mutex
	viewers map[chan [][]byte]bool
	next    int
	frozen  bool
}

func (s *stream) kind(nal []byte) (kind int, picture bool) {
	if s.h265 {
		kind = int(nal[0] >> 1 & 0x3f)
		return kind, kind < 32
	}
	kind = int(nal[0] & 0x1f)
	return kind, kind >= 1 && kind <= 5
}

func load(name string) *stream {
	raw, err := media.ReadFile("media/" + name)
	if err != nil {
		log.Fatal(err)
	}
	s := &stream{h265: strings.HasSuffix(name, "265"), viewers: map[chan [][]byte]bool{}}
	var current [][]byte
	hasPicture := false
	seen := map[int]bool{}
	for _, nal := range splitAnnexB(raw) {
		kind, picture := s.kind(nal)
		first := picture && (s.h265 && nal[2]&0x80 != 0 || !s.h265 && nal[1]&0x80 != 0)
		if hasPicture && (!picture || first) {
			s.frames, current, hasPicture = append(s.frames, current), nil, false
		}
		isSet := s.h265 && kind >= 32 && kind <= 34 || !s.h265 && (kind == 7 || kind == 8)
		if isSet && !seen[kind] {
			seen[kind] = true
			s.sets = append(s.sets, nal)
		}
		current = append(current, nal)
		hasPicture = hasPicture || picture
	}
	s.frames = append(s.frames, current)
	go s.run()
	return s
}

func splitAnnexB(b []byte) (nals [][]byte) {
	start := -1
	for i := 0; i+3 <= len(b); i++ {
		if b[i] == 0 && b[i+1] == 0 && b[i+2] == 1 {
			if start >= 0 {
				nals = append(nals, []byte(strings.TrimRight(string(b[start:i]), "\x00")))
			}
			start = i + 3
			i += 2
		}
	}
	return append(nals, b[start:])
}

// run plays in real time whether or not anyone is watching, so viewers join
// partway between keyframes, as they do on a real NVR.
func (s *stream) run() {
	for range time.Tick(40 * time.Millisecond) {
		s.mu.Lock()
		if !s.frozen {
			frame := s.frames[s.next%len(s.frames)]
			s.next++
			for v := range s.viewers {
				select {
				case v <- frame:
				default:
				}
			}
		}
		s.mu.Unlock()
	}
}

func (s *stream) isFrozen() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.frozen
}

// ---- RTSP

func h(s string) string { sum := md5.Sum([]byte(s)); return hex.EncodeToString(sum[:]) }

var field = regexp.MustCompile(`(\w+)="([^"]*)"`)

// whatWasWrong tells a mistyped password from one the app shouldn't have sent.
func whatWasWrong(f map[string]string, method, nonce string) string {
	if f["username"] != *user {
		return fmt.Sprintf("user %q", f["username"])
	}
	if f["nonce"] != nonce {
		return "another nonce"
	}
	is := func(password string) bool {
		return f["response"] == h(h(*user+":NVR:"+password)+":"+nonce+":"+h(method+":"+f["uri"]))
	}
	if is("not it") {
		return "the test's wrong password"
	}
	// Keys whose shift was missed, or stayed down
	shifted := map[rune]rune{'@': '2', '#': '3', ':': ';', '/': '?', '1': '!'}
	places := []rune(*password)
	for n := 1; n < 1<<len(places); n++ {
		typed := []rune(*password)
		for i, r := range places {
			if n>>i&1 == 0 {
				continue
			}
			if other, ok := shifted[r]; ok {
				typed[i] = other
			} else {
				typed[i] = unicode.ToUpper(r)
			}
		}
		if is(string(typed)) {
			return fmt.Sprintf("mistyped as %q", string(typed))
		}
	}
	return "some other password"
}

// login returns "" when the request may go ahead, or the status to refuse with.
func login(authorization, method, nonce string) string {
	mu.Lock()
	defer mu.Unlock()
	if wrong >= lockAfter {
		return "403 Forbidden"
	}
	if authorization == "" {
		return "401 Unauthorized"
	}
	f := map[string]string{}
	for _, m := range field.FindAllStringSubmatch(authorization, -1) {
		f[m[1]] = m[2]
	}
	want := h(h(*user+":NVR:"+*password) + ":" + nonce + ":" + h(method+":"+f["uri"]))
	if f["username"] != *user || f["nonce"] != nonce || f["response"] != want {
		wrong++
		log.Printf("wrong login %d: %s", wrong, whatWasWrong(f, method, nonce))
		return "401 Unauthorized"
	}
	return ""
}

// ---- Recordings

const (
	compact = "20060102T150405Z"
	long    = "2006-01-02T15:04:05Z"
	clip    = 30 * time.Minute
)

type span struct{ from, to time.Time }

var (
	footage  *stream
	trackURL = regexp.MustCompile(`/Streaming/tracks/(\d+)/?\?starttime=(\w+)&endtime=(\w+)`)
	// Recordings are counted from here, which each test moves to when it begins.
	startedAt atomic.Int64
	// Like a busy real NVR: slow to list and find footage, with room for only two
	// playbacks at once. Guarded by mu.
	slow      bool
	playbacks int
	// Won't say what its cameras are called, the next time it's asked. Guarded by mu.
	shy bool
	// Whether to take long to ask for the login of the next who wants to talk
	ponders atomic.Bool
)

func isSlow() bool {
	mu.Lock()
	defer mu.Unlock()
	return slow
}

func clock() time.Time {
	return time.Now().UTC().Add(time.Duration(*ahead) * time.Hour).Truncate(time.Second)
}

// zone is how far ahead it is, as "+02:00".
func zone() string { return fmt.Sprintf("%+03d:00", *ahead) }

func started() time.Time { return time.Unix(startedAt.Load(), 0).UTC() }

func recorded(t time.Time) bool {
	ago := started().Sub(t)
	return t.Before(clock()) && ago < 72*time.Hour && !(ago <= 3*time.Hour && ago > 2*time.Hour)
}

func clips(from, to time.Time) (found []span) {
	for t := started().Add(-72 * time.Hour); t.Before(clock()); t = t.Add(clip) {
		end := t.Add(clip)
		if now := clock(); end.After(now) {
			end = now
		}
		if recorded(t) && end.After(from) && t.Before(to) {
			found = append(found, span{t, end})
		}
	}
	return found
}

var searched = regexp.MustCompile(`(?s)<trackID>(\d+)</trackID>.*<startTime>(.+)</startTime><endTime>(.+)</endTime>.*<searchResultPostion>`)

func search(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	m := searched.FindSubmatch(body)
	if m == nil {
		http.Error(w, "badXmlContent", http.StatusBadRequest)
		return
	}
	if isSlow() {
		time.Sleep(700 * time.Millisecond)
	}
	from, _ := time.Parse(long, string(m[2]))
	to, _ := time.Parse(long, string(m[3]))
	found, status := clips(from, to), "OK"
	if strings.Contains(string(body), "recordType.meta.std-cgi.com/motion<") {
		var moved []span
		for _, c := range found {
			from := c.from.Add(10 * time.Minute)
			if to := from.Add(2 * time.Minute); to.Before(clock()) {
				moved = append(moved, span{from, to})
			}
		}
		found = moved
	}
	if len(found) == 0 {
		status = "NO MATCHES"
	}
	if len(found) > 10 {
		found, status = found[:10], "MORE"
	}
	fmt.Fprintf(w, `<?xml version="1.0" encoding="UTF-8"?><CMSearchResult version="1.0" xmlns="http://www.hikvision.com/ver20/XMLSchema"><responseStatus>true</responseStatus><responseStatusStrg>%s</responseStatusStrg><numOfMatches>%d</numOfMatches><matchList>`, status, len(found))
	for _, c := range found {
		fmt.Fprintf(w, `<searchMatchItem><trackID>%s</trackID><timeSpan><startTime>%s</startTime><endTime>%s</endTime></timeSpan></searchMatchItem>`, m[1], c.from.Format(long), c.to.Format(long))
	}
	fmt.Fprint(w, `</matchList></CMSearchResult>`)
}

func serve(conn net.Conn, streams map[string]*stream) {
	defer conn.Close()
	random := make([]byte, 16)
	_, _ = rand.Read(random)
	nonce := hex.EncodeToString(random)
	in := bufio.NewReader(conn)
	var out sync.Mutex
	var watching *stream
	frames := make(chan [][]byte, 50)
	defer func() {
		if watching != nil {
			watching.mu.Lock()
			delete(watching.viewers, frames)
			watching.mu.Unlock()
		}
		close(frames)
	}()
	first, hears := true, false
	var playing *span
	var track byte
	gone := make(chan struct{})
	defer close(gone)
	for {
		line, err := in.ReadString('\n')
		if err != nil {
			return
		}
		parts := strings.Fields(line)
		if len(parts) != 3 {
			log.Printf("bad request line %q", line)
			return
		}
		header, err := textproto.NewReader(in).ReadMIMEHeader()
		if err != nil {
			return
		}
		method, uri := parts[0], parts[1]
		reply := func(status string, headers []string, body string) {
			out.Lock()
			defer out.Unlock()
			fmt.Fprintf(conn, "RTSP/1.0 %s\r\nCSeq: %s\r\n", status, header.Get("CSeq"))
			for _, h := range headers {
				fmt.Fprintf(conn, "%s\r\n", h)
			}
			if body != "" {
				fmt.Fprintf(conn, "Content-Length: %d\r\n", len(body))
			}
			fmt.Fprintf(conn, "\r\n%s", body)
		}
		if refuse := login(header.Get("Authorization"), method, nonce); refuse != "" {
			reply(refuse, []string{
				fmt.Sprintf(`WWW-Authenticate: Digest realm="NVR", nonce="%s", stale="FALSE"`, nonce),
				`WWW-Authenticate: Basic realm="NVR"`,
			}, "")
			continue
		}
		if first {
			first = false
			mu.Lock()
			accepted++
			mu.Unlock()
		}
		if m := trackURL.FindStringSubmatch(uri); m != nil {
			playing = nil
			from, err1 := time.Parse(compact, m[2])
			to, err2 := time.Parse(compact, m[3])
			if err1 == nil && err2 == nil && streams[m[1]] != nil && strings.HasSuffix(m[1], "01") && from.Before(to) && recorded(from) {
				playing, track = &span{from, to}, m[1][0]
			}
		}
		if strings.Contains(uri, "/Streaming/tracks/") {
			if playing == nil {
				reply("404 Not Found", nil, "")
				continue
			}
			base := uri[:strings.Index(uri, "/Streaming")] + "/Streaming/tracks/101/"
			switch method {
			case "DESCRIBE":
				reply("200 OK", []string{"Content-Type: application/sdp", "Content-Base: " + base}, footage.sdp(base, '1'))
			case "SETUP":
				reply("200 OK", []string{"Session: 99;timeout=60", "Transport: RTP/AVP/TCP;unicast;interleaved=0-1"}, "")
			case "PLAY":
				if isSlow() {
					mu.Lock()
					isFull := playbacks >= 2
					if !isFull {
						playbacks++
					}
					mu.Unlock()
					if isFull {
						reply("453 Not Enough Bandwidth", nil, "")
						continue
					}
					defer func() {
						time.AfterFunc(500*time.Millisecond, func() {
							mu.Lock()
							playbacks--
							mu.Unlock()
						})
					}()
					time.Sleep(1200 * time.Millisecond)
				}
				// How recorders take being asked to go faster isn't known, so each
				// camera does something else: 1 squeezes the timestamps, 2 leaves
				// them, 3 refuses, and 4 takes no notice and sends no faster.
				scale, squeeze, pace := 1.0, 1.0, time.Duration(0)
				if wanted, err := strconv.ParseFloat(header.Get("Scale"), 64); err == nil {
					pace = 40 * time.Millisecond
					switch track {
					case '1':
						scale, squeeze = wanted, wanted
					case '2':
						scale = wanted
					case '3':
						reply("451 Parameter Not Understood", nil, "")
						continue
					}
				}
				answer := []string{"Session: 99"}
				if scale != 1 {
					answer = append(answer, fmt.Sprintf("Scale: %.3f", scale))
				}
				reply("200 OK", answer, "")
				mu.Lock()
				played = playing.from.Format(compact)
				if header.Get("Rate-Control") == "no" {
					copies++
				}
				mu.Unlock()
				go func(count int) {
					all := make(chan [][]byte)
					go footage.sendStamped(conn, &out, all, uint32(3600/squeeze))
					defer close(all)
					began := time.Now()
					for i := range count {
						time.Sleep(time.Until(began.Add(time.Duration(float64(i) * float64(pace) / scale))))
						select {
						case all <- footage.frames[i%len(footage.frames)]:
						case <-gone:
							return
						}
					}
				}(int(playing.to.Sub(playing.from).Seconds() * 25))
			default:
				reply("200 OK", nil, "")
				if method == "TEARDOWN" {
					return
				}
			}
			continue
		}
		match := regexp.MustCompile(`(?i)/Streaming/Channels/(\d+)`).FindStringSubmatch(uri)
		var s *stream
		if match != nil {
			s = streams[match[1]]
		}
		if s == nil {
			reply("404 Not Found", nil, "")
			continue
		}
		base := uri[:strings.Index(strings.ToLower(uri), "/streaming")] + "/Streaming/Channels/" + match[1] + "/"
		switch method {
		case "OPTIONS":
			reply("200 OK", []string{"Public: OPTIONS, DESCRIBE, PLAY, SETUP, TEARDOWN"}, "")
		case "DESCRIBE":
			reply("200 OK", []string{"Content-Type: application/sdp", "Content-Base: " + base}, s.sdp(base, match[1][0]))
		case "SETUP":
			if strings.HasSuffix(uri, "trackID=2") {
				if match[1][0] == '3' {
					reply("461 Unsupported Transport", nil, "")
					continue
				}
				hears = true
				reply("200 OK", []string{"Session: 1273222592;timeout=60", "Transport: RTP/AVP/TCP;unicast;interleaved=2-3;ssrc=4b7a1f2d"}, "")
				continue
			}
			reply("200 OK", []string{"Session: 1273222592;timeout=60", "Transport: RTP/AVP/TCP;unicast;interleaved=0-1;ssrc=4b7a1f2c"}, "")
		case "PLAY":
			reply("200 OK", []string{"Session: 1273222592", "RTP-Info: url=" + base + "trackID=1;seq=1;rtptime=0"}, "")
			watching = s
			s.mu.Lock()
			s.viewers[frames] = true
			s.mu.Unlock()
			go s.send(conn, &out, frames)
			if hears {
				go sendSound(match[1][0], conn, &out, gone)
			}
		case "TEARDOWN":
			reply("200 OK", nil, "")
			return
		default:
			reply("405 Method Not Allowed", nil, "")
		}
	}
}

func (s *stream) sdp(base string, channel byte) string {
	var sets []string
	for _, set := range s.sets {
		sets = append(sets, base64.StdEncoding.EncodeToString(set))
	}
	video := "a=rtpmap:96 H264/90000\r\na=fmtp:96 profile-level-id=420029; packetization-mode=1; sprop-parameter-sets=" + strings.Join(sets, ",")
	if s.h265 {
		video = fmt.Sprintf("a=rtpmap:96 H265/90000\r\na=fmtp:96 sprop-vps=%s; sprop-sps=%s; sprop-pps=%s", sets[0], sets[1], sets[2])
	}
	heard, _ := sound(channel)
	return "v=0\r\no=- 1 1 IN IP4 0.0.0.0\r\ns=Media Presentation\r\nc=IN IP4 0.0.0.0\r\nt=0 0\r\na=control:" + base + "\r\n" +
		"m=video 0 RTP/AVP 96\r\nb=AS:5000\r\na=recvonly\r\na=control:" + base + "trackID=1\r\n" + video + "\r\n" +
		heard + "a=control:" + base + "trackID=2\r\n"
}

func (s *stream) send(conn io.Writer, out *sync.Mutex, frames <-chan [][]byte) {
	s.sendStamped(conn, out, frames, 3600)
}

func (s *stream) sendStamped(conn io.Writer, out *sync.Mutex, frames <-chan [][]byte, step uint32) {
	seq, clock := uint16(65500), uint32(4294900000) // both soon wrap round
	packet := func(marker bool, body ...[]byte) {
		payload := []byte{}
		for _, b := range body {
			payload = append(payload, b...)
		}
		p := make([]byte, 16, 16+len(payload))
		p[0], p[1] = '$', 0
		binary.BigEndian.PutUint16(p[2:], uint16(12+len(payload)))
		p[4], p[5] = 0x80, 96
		if marker {
			p[5] |= 0x80
		}
		binary.BigEndian.PutUint16(p[6:], seq)
		binary.BigEndian.PutUint32(p[8:], clock)
		seq++
		out.Lock()
		_, _ = conn.Write(append(p, payload...))
		out.Unlock()
	}
	const size = 1400
	for frame := range frames {
		for i, nal := range frame {
			last := i == len(frame)-1
			if len(nal) <= size {
				packet(last, nal)
				continue
			}
			var head, body []byte
			var kind byte
			if s.h265 {
				kind, head, body = nal[0]>>1&0x3f, []byte{nal[0]&0x81 | 49<<1, nal[1]}, nal[2:]
			} else {
				kind, head, body = nal[0]&0x1f, []byte{nal[0]&0xe0 | 28}, nal[1:]
			}
			for start := true; len(body) > 0; start = false {
				n := min(size, len(body))
				flags := kind
				if start {
					flags |= 0x80
				}
				if n == len(body) {
					flags |= 0x40
				}
				packet(last && n == len(body), head, []byte{flags}, body[:n])
				body = body[n:]
			}
		}
		clock += step
	}
}

// noticeStalls tells of the times a busy Mac doesn't let it run.
func noticeStalls() {
	last := time.Now()
	for range time.Tick(time.Second) {
		if gap := time.Since(last); gap > 4*time.Second {
			log.Printf("TEST the pretend recorder stood still for %.0f s", gap.Seconds())
		}
		last = time.Now()
	}
}

func main() {
	rtsp := flag.String("rtsp", "127.0.0.1:8554", "")
	web := flag.String("http", "127.0.0.1:8080", "")
	open := flag.String("frigate", "127.0.0.1:5050", "")
	locked := flag.String("frigate-locked", "127.0.0.1:5051", "")
	relay := flag.String("ezviz", "127.0.0.1:8666", "")
	flag.Parse()
	startedAt.Store(clock().Unix())
	go noticeStalls()
	streams := map[string]*stream{
		"101": load("wide.h264"), "102": load("small.h264"),
		"201": load("tall.h264"), "202": load("small.h265"),
		"301": load("wide.h264"),
		"401": load("small.h265"), "402": load("small.h264"),
	}
	footage = load("recorded.h264")

	http.HandleFunc("/ISAPI/", func(w http.ResponseWriter, r *http.Request) {
		if refuse := login(r.Header.Get("Authorization"), r.Method, "webnonce"); refuse != "" {
			if strings.HasSuffix(r.URL.Path, "/audioData") && ponders.Swap(false) {
				time.Sleep(4 * time.Second)
			}
			w.Header().Set("WWW-Authenticate", `Digest realm="NVR", nonce="webnonce"`)
			http.Error(w, refuse, http.StatusUnauthorized)
			return
		}
		if m := regexp.MustCompile(`channels/(\d+)/requestKeyFrame$`).FindStringSubmatch(r.URL.Path); m != nil && r.Method == "PUT" {
			s := streams[m[1]]
			if s == nil {
				http.NotFound(w, r)
				return
			}
			s.mu.Lock()
			s.next = 0
			s.mu.Unlock()
			mu.Lock()
			keyframe++
			mu.Unlock()
			return
		}
		if strings.HasPrefix(r.URL.Path, "/ISAPI/System/TwoWayAudio/channels") {
			talk(w, r)
			return
		}
		switch r.URL.Path {
		case "/ISAPI/ContentMgmt/search":
			search(w, r)
			return
		case "/ISAPI/System/time":
			fmt.Fprintf(w, `<?xml version="1.0" encoding="UTF-8"?><Time version="2.0"><timeMode>NTP</timeMode><localTime>%s%s</localTime><timeZone>CST%+d:00:00</timeZone></Time>`, clock().Format("2006-01-02T15:04:05"), zone(), -*ahead)
			return
		}
		if r.URL.Path != "/ISAPI/ContentMgmt/InputProxy/channels" {
			http.NotFound(w, r)
			return
		}
		mu.Lock()
		isShy := shy
		shy = false
		mu.Unlock()
		if isShy {
			http.Error(w, "busy", http.StatusServiceUnavailable)
			return
		}
		fmt.Fprint(w, `<?xml version="1.0" encoding="UTF-8"?><InputProxyChannelList version="1.0" xmlns="http://www.hikvision.com/ver20/XMLSchema">`)
		for i, name := range []string{"Drive", "Garden", "Side gate", "Street"} {
			fmt.Fprintf(w, `<InputProxyChannel><id>%d</id><name>%s</name><sourceInputPortDescriptor><id>9</id><name>no</name><ipAddress>10.0.0.%d</ipAddress></sourceInputPortDescriptor></InputProxyChannel>`, i+1, name, i+2)
		}
		fmt.Fprint(w, `</InputProxyChannelList>`)
	})
	http.HandleFunc("/test/freeze", func(_ http.ResponseWriter, r *http.Request) {
		s := streams[r.FormValue("id")]
		s.mu.Lock()
		s.frozen = r.FormValue("on") == "1"
		s.mu.Unlock()
	})
	// Asks CI's script to show the simulated iPhone a face it knows.
	http.HandleFunc("/test/face", func(_ http.ResponseWriter, r *http.Request) {
		mu.Lock()
		face = r.FormValue("on") == "1"
		mu.Unlock()
	})
	// Asks CI's script for pictures of the screen, while a test is busy holding a
	// finger on it.
	http.HandleFunc("/test/shoot", func(_ http.ResponseWriter, r *http.Request) {
		mu.Lock()
		shoot = r.FormValue("on") == "1"
		mu.Unlock()
	})
	http.HandleFunc("/test/shy", func(_ http.ResponseWriter, _ *http.Request) {
		mu.Lock()
		shy = true
		mu.Unlock()
	})
	http.HandleFunc("/test/slow", func(_ http.ResponseWriter, r *http.Request) {
		mu.Lock()
		slow = r.FormValue("on") == "1"
		mu.Unlock()
	})
	http.HandleFunc("/test/stats", func(w http.ResponseWriter, _ *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		reolinkMu.Lock()
		defer reolinkMu.Unlock()
		frigateMu.Lock()
		defer frigateMu.Unlock()
		talkMu.Lock()
		defer talkMu.Unlock()
		fmt.Fprintf(w, `{"talk":{"seconds":%.2f,"tone":%.0f,"open":%d,"spilt":%.2f},"copies":%d,"wrong":%d,"accepted":%d,"keyframes":%d,"played":"%s","face":%t,"shoot":%t,"clock":"%s","frigate":{"wrong":%d,"logins":%d},"reolink":{"wrong":%d,"logins":%d,"live":%d}}`,
			spoken.seconds(), spoken.tone(), talking, spilt, copies, wrong, accepted, keyframe, played, face, shoot, clock().Format(compact), frigateWrong, frigateLogins, reolinkWrong, reolinkLogins, reolinkLive)
	})
	http.HandleFunc("/test/hush", func(http.ResponseWriter, *http.Request) {
		talkMu.Lock()
		spoken, spilt = heardVoice{}, 0
		talkMu.Unlock()
	})
	http.HandleFunc("/test/ponder", func(http.ResponseWriter, *http.Request) { ponders.Store(true) })
	http.HandleFunc("/test/unlock", func(_ http.ResponseWriter, r *http.Request) {
		mu.Lock()
		wrong = 0
		mu.Unlock()
		ago, _ := strconv.Atoi(r.URL.Query().Get("ago")) // in seconds, to begin at another time of day
		startedAt.Store(clock().Unix() - int64(ago))
	})
	serveEzviz(*relay, streams)
	go func() { log.Fatal(http.ListenAndServe(*web, nil)) }()
	serveReolink(streams)
	serveFrigate(*open, *locked)

	ln, err := net.Listen("tcp", *rtsp)
	if err != nil {
		log.Fatal(err)
	}
	log.Printf("ready on %s and %s", *rtsp, *web)
	for {
		conn, err := ln.Accept()
		if err != nil {
			log.Fatal(err)
		}
		go serve(conn, streams)
	}
}

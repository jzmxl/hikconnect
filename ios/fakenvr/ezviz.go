package main

import (
	"bytes"
	"compress/zlib"
	"crypto/aes"
	"crypto/rand"
	"crypto/rsa"
	"crypto/x509"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Imitates EZVIZ: its web address on the same port as the Hikvision recorder's,
// and the relay that video comes through.
//
// The part of the email before the @ decides how signing in goes: "abroad" is
// first sent to another region, "new" has to enter the code 1234, "robot" the
// letters aB3d, and "old" knows only the older way. Any other just gets in.
//
// Hall sends packets, in the clear, and its relay has moved. Garage's packets
// are encrypted, and its code can be asked for. Shed's stream is encrypted and
// its code can't. Loft isn't connected. The doorbell runs on a battery. There's
// a plug too, which has no pictures.

const ezvizPassword = "p@ss/w#rd:1"

type ezvizCamera struct {
	serial, name, category string
	key                    string
	keyIsSecret            bool
	isStream, isOld        bool // how it sends, and whether it leaves things out
	isOffline              bool
	battery                bool
	full, small            string
}

var ezvizCameras = []ezvizCamera{
	{serial: "E00000001", name: "Hall", category: "IPC", full: "101", small: "102"},
	{serial: "E00000002", name: "Garage", category: "IPC", key: "ABCDEF", isOld: true, full: "401", small: "202"},
	{serial: "E00000003", name: "Shed", category: "IPC", key: "QWERTY", keyIsSecret: true, isStream: true, full: "301", small: "102"},
	{serial: "E00000004", name: "Loft", category: "IPC", isOffline: true},
	{serial: "E00000005", name: "Doorbell", category: "BatteryCamera", battery: true, full: "201", small: "202"},
}

type fakeEzviz struct {
	streams map[string]*stream
	port    int
	key     *rsa.PrivateKey

	mu       sync.Mutex
	next     int
	sessions map[string]bool // whether they still work
	renewals map[string]bool
	passes   map[string]bool
	tries    map[string]int
	logins   int
	wrong    int
	renewed  int
	live     int
	codes    int
	deaf     int // connections to leave without an answer
	woken    int // times the battery camera was asked for video
}

func ezvizJSON(w http.ResponseWriter, value any) { _ = json.NewEncoder(w).Encode(value) }

func meta(code int, more map[string]any) map[string]any {
	reply := map[string]any{"meta": map[string]any{"code": code, "message": ""}}
	for k, v := range more {
		reply[k] = v
	}
	return reply
}

func (e *fakeEzviz) mint(kind string) string {
	e.next++
	return fmt.Sprintf("%s%d", kind, e.next)
}

func (e *fakeEzviz) newSession() (session, renewal string) {
	claims, _ := json.Marshal(map[string]string{"s": e.mint("sign")})
	session = "eyJ9." + base64.RawURLEncoding.EncodeToString(claims) + "." + e.mint("x")
	renewal = e.mint("renewal")
	e.sessions[session], e.renewals[renewal] = true, true
	return
}

func (e *fakeEzviz) login(w http.ResponseWriter, r *http.Request) {
	who, _, _ := strings.Cut(r.FormValue("account"), "@")
	if r.Header.Get("clientNo") != "web_site" || len(r.FormValue("featureCode")) != 32 || r.Header.Get("featureCode") != r.FormValue("featureCode") {
		ezvizJSON(w, meta(400, nil))
		return
	}
	password := r.FormValue("password")
	if strings.HasSuffix(r.URL.Path, "v6") {
		if who == "old" {
			http.NotFound(w, r)
			return
		}
		sealed, _ := base64.StdEncoding.DecodeString(password)
		open, err := rsa.DecryptPKCS1v15(nil, e.key, sealed)
		digest, at, _ := strings.Cut(string(open), ",")
		seconds, _ := strconv.ParseInt(at, 10, 64)
		if err != nil || time.Since(time.Unix(seconds, 0)).Abs() > time.Minute {
			ezvizJSON(w, meta(1402, nil))
			return
		}
		password = digest
	}
	switch {
	case password != h(ezvizPassword):
		e.wrong++
		ezvizJSON(w, meta(1014, nil))
		return
	case who == "abroad" && e.tries[who] == 0:
		e.tries[who]++
		ezvizJSON(w, meta(1100, map[string]any{"loginArea": map[string]any{"apiDomain": "apiius.ezvizlife.com"}}))
		return
	case who == "new" && r.FormValue("smsCode") == "":
		ezvizJSON(w, meta(6002, nil))
		return
	case who == "new" && (r.FormValue("smsCode") != "1234" || r.FormValue("bizType") != "TERMINAL_BIND" || r.FormValue("msgType") != "3"):
		ezvizJSON(w, meta(1012, nil))
		return
	case who == "robot" && r.FormValue("imageCode") != "aB3d":
		ezvizJSON(w, meta(1015, nil))
		return
	}
	e.logins++
	session, renewal := e.newSession()
	ezvizJSON(w, meta(200, map[string]any{
		"loginSession": map[string]any{"sessionId": session, "rfSessionId": renewal},
		"loginUser":    map[string]any{"username": who},
		"loginArea":    map[string]any{"apiDomain": "apiieu.ezvizlife.com"},
	}))
}

func (e *fakeEzviz) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	e.mu.Lock()
	defer e.mu.Unlock()
	_ = r.ParseForm()
	switch r.URL.Path {
	case "/v3/users/publickey":
		der, _ := x509.MarshalPKIXPublicKey(&e.key.PublicKey)
		ezvizJSON(w, meta(200, map[string]any{"publicKey": base64.StdEncoding.EncodeToString(der)}))
		return
	case "/v3/users/login/v5", "/v3/users/login/v6":
		e.login(w, r)
		return
	case "/v3/users/checkcode/mt/unlogin/v5":
		e.codes++
		ezvizJSON(w, meta(200, nil))
		return
	case "/v3/captcha":
		w.Header().Set("Content-Type", "image/png")
		letters, _ := media.ReadFile("media/letters.png")
		_, _ = w.Write(letters)
		return
	case "/v3/apigateway/login":
		if renewal := r.FormValue("refreshSessionId"); r.Method == "PUT" && e.renewals[renewal] {
			delete(e.renewals, renewal)
			e.renewed++
			session, next := e.newSession()
			ezvizJSON(w, meta(200, map[string]any{"sessionInfo": map[string]any{"sessionId": session, "refreshSessionId": next}}))
			return
		}
		w.WriteHeader(http.StatusUnauthorized)
		return
	}
	session := r.Header.Get("sessionId")
	if r.URL.Path == "/vtdutoken2" {
		session = r.FormValue("ssid")
	}
	if !e.sessions[session] {
		w.WriteHeader(http.StatusUnauthorized)
		return
	}
	switch {
	case r.URL.Path == "/v3/configurations/system/info":
		ezvizJSON(w, meta(200, map[string]any{"systemConfigInfo": map[string]any{"authAddr": nil}}))
	case r.URL.Path == "/vtdutoken2":
		var claims map[string]string
		raw, _ := base64.RawURLEncoding.DecodeString(strings.Split(session, ".")[1])
		_ = json.Unmarshal(raw, &claims)
		if claims["s"] != r.FormValue("sign") {
			ezvizJSON(w, map[string]any{"retcode": 10001})
			return
		}
		var tokens []string
		for range 3 {
			t := e.mint("pass")
			e.passes[t] = true
			tokens = append(tokens, t)
		}
		ezvizJSON(w, map[string]any{"retcode": 0, "tokens": tokens})
	case r.URL.Path == "/v3/userdevices/v1/resources/pagelist":
		e.list(w, r)
	case strings.HasPrefix(r.URL.Path, "/v3/streaming/vtm/"):
		ezvizJSON(w, meta(200, map[string]any{"streamServerConfig": map[string]any{"externalIp": "127.0.0.1", "port": e.port}}))
	case r.URL.Path == "/v3/streaming/v2/records":
		e.records(w, r)
	case r.URL.Path == "/api/device/query/encryptkey":
		for _, c := range ezvizCameras {
			if c.serial == r.FormValue("serial") && !c.keyIsSecret {
				ezvizJSON(w, map[string]any{"resultCode": "0", "encryptkey": c.key})
				return
			}
		}
		ezvizJSON(w, map[string]any{"resultCode": "20002"})
	default:
		log.Printf("ezviz: %s?", r.URL.Path)
		http.NotFound(w, r)
	}
}

// list gives two devices at a time.
func (e *fakeEzviz) list(w http.ResponseWriter, r *http.Request) {
	offset, _ := strconv.Atoi(r.FormValue("offset"))
	limit, _ := strconv.Atoi(r.FormValue("limit"))
	page := offset / limit
	devices, resources, vtm, status := []any{}, []any{}, map[string]any{}, map[string]any{}
	for i, c := range ezvizCameras {
		if i/2 != page {
			continue
		}
		port := e.port
		if i == 0 {
			port = 1 // where it was before
		}
		id := "Video@" + c.serial
		devices = append(devices, map[string]any{"name": c.name, "deviceSerial": c.serial, "deviceCategory": c.category, "status": map[bool]int{true: 0, false: 1}[c.isOffline]})
		resources = append(resources, map[string]any{"resourceId": id, "resourceName": c.name, "deviceSerial": c.serial, "localIndex": "1", "streamBizUrl": "biz=1&note=a%26b"})
		vtm[id] = map[string]any{"externalIp": "127.0.0.1", "domain": "nowhere.invalid", "port": port}
		more := map[string]any{"timeZone": "UTC" + zone()}
		if c.battery {
			more["powerRemaining"] = 80
		}
		status[c.serial] = map[string]any{"isEncrypt": map[bool]int{true: 1}[c.key != ""], "optionals": more}
	}
	last := (len(ezvizCameras) - 1) / 2
	if page == last {
		devices = append(devices, map[string]any{"name": "Lamp", "deviceSerial": "P00000001", "deviceCategory": "Socket"})
	}
	ezvizJSON(w, meta(200, map[string]any{"deviceInfos": devices, "resourceInfos": resources, "VTM": vtm, "STATUS": status, "page": map[string]any{"hasNext": page < last}}))
}

// records numbers a camera's channel from nought, and packs its answer.
func (e *fakeEzviz) records(w http.ResponseWriter, r *http.Request) {
	from, err1 := time.Parse("2006-01-02T15:04:05", r.FormValue("startTime"))
	to, err2 := time.Parse("2006-01-02T15:04:05", r.FormValue("stopTime"))
	size, _ := strconv.Atoi(r.FormValue("size"))
	if err1 != nil || err2 != nil {
		ezvizJSON(w, meta(400, nil))
		return
	}
	found := []map[string]any{}
	if r.FormValue("channelNo") == "0" {
		for _, f := range files(from, to) {
			if len(found) < size {
				found = append(found, map[string]any{"B": f.from.Format("2006-01-02T15:04:05"), "E": f.to.Format("2006-01-02T15:04:05")})
			}
		}
	}
	raw, _ := json.Marshal(found)
	var packed bytes.Buffer
	z := zlib.NewWriter(&packed)
	_, _ = z.Write(raw)
	_ = z.Close()
	ezvizJSON(w, meta(200, map[string]any{"records": base64.StdEncoding.EncodeToString(packed.Bytes())}))
}

// ---- The relay

func fieldText(number int, text string) []byte {
	return append(binary.AppendUvarint(binary.AppendUvarint(nil, uint64(number<<3|2)), uint64(len(text))), text...)
}

func readFields(b []byte) map[int]string {
	fields := map[int]string{}
	for len(b) > 0 {
		key, n := binary.Uvarint(b)
		b = b[max(n, 1):]
		value, n := binary.Uvarint(b)
		b = b[max(n, 1):]
		if key&7 == 2 && int(value) <= len(b) {
			fields[int(key>>3)] = string(b[:value])
			b = b[value:]
		} else {
			fields[int(key>>3)] = strconv.Itoa(int(value))
		}
	}
	return fields
}

func (e *fakeEzviz) relay(conn net.Conn) {
	defer conn.Close()
	var out sync.Mutex
	send := func(channel byte, code uint16, body []byte) error {
		p := binary.BigEndian.AppendUint16([]byte{'$', channel}, uint16(len(body)))
		p = binary.BigEndian.AppendUint16(append(p, 0, 0), code)
		out.Lock()
		defer out.Unlock()
		_, err := conn.Write(append(p, body...))
		return err
	}
	gone := make(chan struct{})
	defer close(gone)
	e.mu.Lock()
	isDeaf := e.deaf > 0
	if isDeaf {
		e.deaf--
	}
	e.mu.Unlock()
	if isDeaf {
		_, _ = io.Copy(io.Discard, conn)
		return
	}
	head := make([]byte, 8)
	for first := true; ; first = false {
		_ = conn.SetReadDeadline(time.Now().Add(8 * time.Second)) // it wants to hear something every five
		if _, err := io.ReadFull(conn, head); err != nil {
			return
		}
		body := make([]byte, binary.BigEndian.Uint16(head[2:]))
		if _, err := io.ReadFull(conn, body); err != nil {
			return
		}
		fields := readFields(body)
		switch code := binary.BigEndian.Uint16(head[6:]); {
		case code == 0x132 && fields[1] == "stream-1":
			_ = send(0, 0x133, fieldText(1, "stream-1"))
		case code == 0x133:
		case code == 0x13b && first:
			result, camera, query := e.wanted(fields)
			if result != 0 {
				reply := binary.AppendUvarint([]byte{8}, uint64(result))
				if result == 5000 {
					reply = append(append(reply, fieldText(5, "key-for-this")...), fieldText(7, strings.Replace(fields[1], "127.0.0.1", "localhost", 1))...)
				}
				_ = send(0, 0x13c, reply)
				if result == 5000 {
					return
				}
				continue
			}
			_ = send(0, 0x13c, append([]byte{8, 0}, fieldText(4, "stream-1")...))
			_ = send(0, 0x132, fieldText(1, "stream-1"))
			go func() {
				e.play(camera, query, gone, func(b []byte) error { return send(1, 0, b) })
				if query.Get("begin") != "" {
					_ = conn.Close()
				}
			}()
		default:
			log.Printf("ezviz: relay asked %x with %v", code, fields)
			return
		}
	}
}

// wanted returns a result, 5000 for sending them on.
func (e *fakeEzviz) wanted(fields map[int]string) (int, *ezvizCamera, url.Values) {
	e.mu.Lock()
	defer e.mu.Unlock()
	u, err := url.Parse(fields[1])
	if err != nil || u.Scheme != "ysproto" || fields[3] == "" || fields[3] != fields[6] {
		return 5407, nil, nil
	}
	q := u.Query()
	if !e.passes[q.Get("ssn")] || q.Get("note") != "a&b" || q.Get("auth") != "1" || q.Get("chn") != "1" {
		return 5406, nil, nil
	}
	if fields[2] == "" {
		return 5000, nil, nil
	}
	if fields[2] != "key-for-this" {
		return 5406, nil, nil
	}
	delete(e.passes, q.Get("ssn"))
	for i, c := range ezvizCameras {
		if c.serial != q.Get("dev") {
			continue
		}
		if c.isOffline {
			return 5404, nil, nil
		}
		if c.battery {
			e.woken++
		}
		return 0, &ezvizCameras[i], q
	}
	return 5404, nil, nil
}

func (e *fakeEzviz) play(c *ezvizCamera, q url.Values, gone chan struct{}, send func([]byte) error) {
	s, live := e.streams[c.full], q.Get("begin") == ""
	if q.Get("stream") == "2" && live {
		s = e.streams[c.small]
	}
	header := 1
	if s.h265 {
		header = 2
	}
	cover := func(nal []byte) []byte {
		nal = append([]byte{}, nal...)
		if c.key != "" {
			hide(nal[header:min(len(nal), header+4096)], c.key)
		}
		return nal
	}
	if live {
		e.mu.Lock()
		e.live++
		e.mu.Unlock()
		defer func() {
			e.mu.Lock()
			e.live--
			e.mu.Unlock()
		}()
		_ = send(append([]byte("IMKH"), make([]byte, 36)...))
		frames := make(chan [][]byte, 50)
		s.mu.Lock()
		s.viewers[frames] = true
		s.mu.Unlock()
		defer func() {
			s.mu.Lock()
			delete(s.viewers, frames)
			s.mu.Unlock()
		}()
		packets := &ezvizPackets{h265: s.h265, isOld: c.isOld, send: send}
		pictures, sounds := 0, 0
		for {
			select {
			case <-gone:
				return
			case frame := <-frames:
				clock := uint32(0xffff0000) + uint32(pictures)*3600
				var nals [][]byte
				for _, nal := range frame {
					nals = append(nals, cover(nal))
				}
				var err error
				if c.isStream {
					err = send(program(nals, uint64(pictures)*3600, pictures%25 == 0))
				} else {
					err = packets.picture(nals, clock)
				}
				if err != nil {
					return
				}
				pictures++
				for ; float64(sounds)*0.064 < float64(pictures)*0.04; sounds++ {
					sound := append([]byte{}, aac()[sounds%len(aac())]...)
					if c.key != "" {
						hide(sound[7:], c.key)
					}
					if c.isStream {
						_ = send(pes(0xc0, sound, uint64(pictures)*3600, false))
					} else {
						_ = packets.sound(sound[7:], uint32(sounds)*1024)
					}
				}
			}
		}
	}
	from, err1 := time.Parse(compact, q.Get("begin"))
	to, err2 := time.Parse(compact, q.Get("end"))
	if err1 != nil || err2 != nil || q.Get("etp") != "1" || q.Get("cln") != "3" || !recorded(from) {
		return
	}
	mu.Lock()
	played = from.Format(compact)
	mu.Unlock()
	header = 1
	i := int(from.Unix()*25) % len(footage.frames)
	for {
		if _, isKey := footage.item(i, 0, 0, time.Time{}); isKey {
			break
		}
		i++
	}
	began := time.Now()
	for n := 0; from.Before(to) && recorded(from); n++ {
		var nals [][]byte
		for _, nal := range footage.frames[i%len(footage.frames)] {
			nals = append(nals, cover(nal))
		}
		all := program(nals, uint64(n)*3600, n%25 == 0)
		for len(all) > 0 { // cut wherever it happens to be
			size := min(1400, len(all))
			if send(all[:size]) != nil {
				return
			}
			all = all[size:]
		}
		i++
		from = from.Add(40 * time.Millisecond)
		time.Sleep(time.Until(began.Add(time.Duration(n) * 20 * time.Millisecond)))
	}
	_ = send([]byte{0, 0, 1, 0xb9})
}

// hide encrypts whole blocks one by one and leaves the rest.
func hide(b []byte, code string) {
	key := make([]byte, 16)
	copy(key, code)
	block, _ := aes.NewCipher(key)
	for ; len(b) >= 16; b = b[16:] {
		block.Encrypt(b, b)
	}
}

type ezvizPackets struct {
	h265, isOld bool
	sequence    uint16
	noise       uint16
	send        func([]byte) error
}

func (p *ezvizPackets) packet(kind byte, last bool, sequence uint16, clock uint32, notes, body []byte) error {
	head := []byte{0x80, kind}
	if last {
		head[1] |= 0x80
	}
	head = binary.BigEndian.AppendUint32(binary.BigEndian.AppendUint16(head, sequence), clock)
	head = append(head, 0, 0, 0, 7)
	if notes != nil {
		head[0] |= 0x10
		notes = append(notes, make([]byte, (4-len(notes)%4)%4)...)
		head = append(append(head, 0x40, 0), byte(len(notes)/4>>8), byte(len(notes)/4))
		head = append(head, notes...)
	}
	return p.send(append(head, body...))
}

func (p *ezvizPackets) picture(nals [][]byte, clock uint32) error {
	// Says H.265 is number 15, which it isn't.
	notes := []byte{0x45, 2, 0x1b, 96, 0x45, 2, 0x0f, 104, 0x43, 10, 0, 0, 0, 0, 250, 0, 0, 0, 0, 0}
	if p.h265 {
		notes[2], notes[3] = 0x24, 15
	}
	const size = 1200
	send := func(last bool, body []byte) error {
		p.sequence++
		return p.packet(96, last, p.sequence, clock, notes, body)
	}
	for i, nal := range nals {
		isLast := i == len(nals)-1
		if len(nal) <= size {
			if err := send(isLast, nal); err != nil {
				return err
			}
			continue
		}
		var head []byte
		var kind byte
		body := nal[1:]
		if p.h265 {
			kind, head, body = nal[0]>>1&0x3f, []byte{nal[0]&0x81 | 49<<1, nal[1]}, nal[2:]
		} else {
			kind, head = nal[0]&0x1f, []byte{nal[0]&0xe0 | 28}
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
			whole := append(append([]byte{}, head...), flags)
			if p.isOld && p.h265 && !start && isLast {
				whole = head // which piece it is goes unsaid
				if fake := body[0] & 0xbf; fake == kind || fake == nal[0]&0xbf {
					whole = append(append([]byte{}, head...), nal[0]|flags&0x40) // or half said
				}
			}
			if err := send(isLast && n == len(body), append(append([]byte{}, whole...), body[:n]...)); err != nil {
				return err
			}
			body = body[n:]
		}
	}
	return nil
}

func (p *ezvizPackets) sound(body []byte, clock uint32) error {
	p.noise++
	return p.packet(104, true, p.noise, clock, nil, append(binary.BigEndian.AppendUint16([]byte{0, 16}, uint16(len(body)<<3)), body...))
}

// pes is one piece of a stream, which may leave its size out.
func pes(kind byte, body []byte, at uint64, isOpen bool) []byte {
	size := 8 + len(body)
	if isOpen {
		size = 0
	}
	return append([]byte{0, 0, 1, kind, byte(size >> 8), byte(size), 0x80, 0x80, 5,
		0x21 | byte(at>>29&14), byte(at >> 22), byte(at>>14) | 1, byte(at >> 7), byte(at<<1) | 1}, body...)
}

// program is a picture as part of a stream. Pieces are at most 32 kB, and now
// and then one claims less than it has.
func program(nals [][]byte, at uint64, isKey bool) []byte {
	all := []byte{0, 0, 1, 0xba, 0x44, 0, 4, 0, 4, 1, 0, 0, 3, 0xf8}
	if isKey {
		all = append(all, 0, 0, 1, 0xbb, 0, 6, 0x80, 0, 1, 4, 0xe1, 0x7f)
		all = append(all, 0, 0, 1, 0xbc, 0, 18, 0xe0, 0xff, 0, 0, 0, 8, 0x1b, 0xe0, 0, 0, 0x0f, 0xc0, 0, 0, 1, 2, 3, 4)
	}
	var body []byte
	for _, nal := range nals {
		body = append(append(body, 0, 0, 0, 1), nal...)
	}
	for first := true; len(body) > 0; first = false {
		n := min(32000, len(body))
		piece := pes(0xe0, body[:n], at, len(body) <= n && at%(3600*7) == 0)
		if first && len(body) > 500 && at%(3600*5) == 0 {
			binary.BigEndian.PutUint16(piece[4:], 408)
		}
		all, body = append(all, piece...), body[n:]
	}
	return all
}

func serveEzviz(address string, streams map[string]*stream) *fakeEzviz {
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		log.Fatal(err)
	}
	ln, err := net.Listen("tcp", address)
	if err != nil {
		log.Fatal(err)
	}
	e := &fakeEzviz{streams: streams, port: ln.Addr().(*net.TCPAddr).Port, key: key, sessions: map[string]bool{}, renewals: map[string]bool{},
		passes: map[string]bool{}, tries: map[string]int{}}
	for _, path := range []string{"/v3/", "/api/", "/vtdutoken2"} {
		http.Handle(path, e)
	}
	// Ends every session, and with "all" every way to renew one.
	http.HandleFunc("/test/ezviz/expire", func(_ http.ResponseWriter, r *http.Request) {
		e.mu.Lock()
		defer e.mu.Unlock()
		clear(e.sessions)
		clear(e.passes)
		if r.FormValue("all") == "1" {
			clear(e.renewals)
		}
	})
	http.HandleFunc("/test/ezviz/ignore", func(http.ResponseWriter, *http.Request) {
		e.mu.Lock()
		defer e.mu.Unlock()
		e.deaf++
	})
	http.HandleFunc("/test/ezviz/stats", func(w http.ResponseWriter, _ *http.Request) {
		e.mu.Lock()
		defer e.mu.Unlock()
		ezvizJSON(w, map[string]int{"logins": e.logins, "wrong": e.wrong, "renewed": e.renewed, "live": e.live, "codes": e.codes, "woken": e.woken})
	})
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				log.Fatal(err)
			}
			go e.relay(conn)
		}
	}()
	return e
}

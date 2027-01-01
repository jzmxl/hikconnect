package main

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/md5"
	"encoding/binary"
	"encoding/hex"
	"flag"
	"fmt"
	"hash/crc32"
	"log"
	"math/rand"
	"net"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

// The rest of this file imitates Reolink's servers and some recorders behind
// them, on UDP. What the recorder is like depends on its UID's last digit:
//
//	1 answers directly, 2 calls back instead, 3 can only be relayed,
//	4 never answers, 5 is a single camera that doesn't list itself,
//	6 and 7 can't share a connection, and 6 doesn't list its cameras.
//	2 reads through everything that happened to find what's asked for.
//
// They tell a connection's streams apart by their handles. Asking for another
// with the same one ends the first, or on 7 is refused. To 6 and 7 all small
// streams are the same, and all full ones.
//
// Any other UID is unknown. It hangs up without heartbeats, drops and shuffles
// packets, and counts wrong passwords like the other one.

var (
	lookupAt = flag.String("reolink", "127.0.0.1:9999", "")
	loss     = flag.Int("loss", 40, "drop one video packet in this many")

	reolinkMu     sync.Mutex
	reolinkWrong  int
	reolinkLogins int
	reolinkLive   int // connections open now
)

const reolinkUID = "95270000FAKE000"

var pattern = []byte{0x1f, 0x2d, 0x3c, 0x4b, 0x5a, 0x69, 0x78, 0xff}

func le(words ...uint32) (b []byte) {
	for _, w := range words {
		b = binary.LittleEndian.AppendUint32(b, w)
	}
	return b
}

func scramble(b []byte, tid uint32) []byte {
	key := []uint32{0x1f2d3c4b, 0x5a6c7f8d, 0x38172e4b, 0x8271635a, 0x863f1a2b, 0xa5c6f7d8, 0x8371e1b4, 0x17f2d3a5}
	out := make([]byte, len(b))
	for i := range b {
		out[i] = b[i] ^ byte((key[i/4%8]+tid)>>(8*(i%4)))
	}
	return out
}

// Go's checksum inverts on the way in and out. Theirs doesn't.
func bareCRC(b []byte) uint32 { return ^crc32.Update(^uint32(0), crc32.IEEETable, b) }

func helloPacket(tid uint32, xml string) []byte {
	body := scramble([]byte("<P2P>"+xml+"</P2P>"), tid)
	return append(le(0x2a87cf3a, uint32(len(body)), 1, tid, bareCRC(body)), body...)
}

func tag(xml, name string) string {
	if m := regexp.MustCompile(`(?s)<` + name + `(?: [^>]*)?>(.*?)</` + name + `>`).FindStringSubmatch(xml); m != nil {
		return strings.TrimSpace(m[1])
	}
	return ""
}

type udp struct{ *net.UDPConn }

func listenUDP(port int) udp {
	conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: port})
	if err != nil {
		log.Fatal(err)
	}
	return udp{conn}
}

func (u udp) address() string {
	a := u.LocalAddr().(*net.UDPAddr)
	return fmt.Sprintf("<ip>127.0.0.1</ip><port>%d</port>", a.Port)
}

// each calls back for every greeting that arrives, and passes on the rest.
func (u udp) each(hello func(tid uint32, xml string, from *net.UDPAddr), other func(b []byte, from *net.UDPAddr)) {
	b := make([]byte, 4096)
	for {
		n, from, err := u.ReadFromUDP(b)
		if err != nil {
			log.Fatal(err)
		}
		p := bytes.Clone(b[:n])
		if n >= 20 && binary.LittleEndian.Uint32(p) == 0x2a87cf3a {
			tid := binary.LittleEndian.Uint32(p[12:])
			if bareCRC(p[20:]) != binary.LittleEndian.Uint32(p[16:]) {
				log.Fatal("bad checksum")
			}
			hello(tid, string(scramble(p[20:], tid)), from)
		} else if other != nil {
			other(p, from)
		}
	}
}

func serveReolink(streams map[string]*stream) {
	host, port, _ := net.SplitHostPort(*lookupAt)
	number, _ := strconv.Atoi(port)
	_ = host
	lookup, register, direct, relay, silent := listenUDP(number), listenUDP(0), listenUDP(0), listenUDP(0), listenUDP(0)
	r := &reolink{streams: streams, sessions: map[string]*reolinkSession{}}

	go lookup.each(func(tid uint32, xml string, from *net.UDPAddr) {
		if tag(xml, "C2M_Q") == "" {
			return
		}
		lookup.WriteToUDP(helloPacket(tid, "<M2C_Q_R><reg>"+register.address()+"</reg><relay>"+relay.address()+"</relay><log><ip>1.2.3.4</ip><port>1</port></log></M2C_Q_R>"), from)
	}, nil)

	go register.each(func(tid uint32, xml string, from *net.UDPAddr) {
		if tag(xml, "C2R_CFM") != "" {
			return
		}
		uid, cid := tag(xml, "uid"), tag(xml, "cid")
		digit := strings.TrimPrefix(uid, reolinkUID)
		if len(digit) != 1 || !strings.Contains("1234567", digit) {
			register.WriteToUDP(helloPacket(tid, "<R2C_C_R><rsp>-3</rsp></R2C_C_R>"), from)
			return
		}
		s := r.introduce(digit, cid)
		dev, dmap, relayed := silent.address(), silent.address(), silent.address()
		switch digit {
		case "1", "5", "6", "7":
			dev = direct.address()
		case "2":
			dmap = direct.address()
			go func() {
				time.Sleep(50 * time.Millisecond)
				direct.WriteToUDP(helloPacket(777, fmt.Sprintf("<D2C_T><sid>%s</sid><conn>map</conn><cid>%s</cid><did>%d</did></D2C_T>", s.sid, cid, s.did)), from)
			}()
		case "3":
			relayed = relay.address()
		}
		register.WriteToUDP(helloPacket(tid, "<R2C_C_R><rsp>0</rsp><sid>"+s.sid+"</sid><dev>"+dev+"</dev><dmap>"+dmap+"</dmap><relay>"+relayed+"</relay></R2C_C_R>"), from)
	}, nil)

	go silent.each(func(uint32, string, *net.UDPAddr) {}, nil)
	for _, u := range []udp{direct, relay} {
		go u.each(func(tid uint32, xml string, from *net.UDPAddr) { r.greet(u, tid, xml, from) },
			func(b []byte, from *net.UDPAddr) { r.packet(b) })
	}
}

type reolink struct {
	streams  map[string]*stream
	mu       sync.Mutex
	sessions map[string]*reolinkSession // by the caller's id
	next     int
}

type reolinkSession struct {
	r        *reolink
	digit    string
	sid, cid string
	did      uint32

	mu       sync.Mutex
	conn     udp
	to       *net.UDPAddr
	isOpen   bool
	beatAt   time.Time
	nextIn   uint32
	early    map[uint32][]byte
	in       []byte
	nextOut  uint32
	sent     map[uint32]*sentPacket
	nonce    string
	key      cipher.Block
	isIn     bool
	previews map[uint16]*preview
	looking  *looking // at a recording
	seekTo   time.Time
	searches map[int]*finding
	line     *reolinkLine // someone's talking
	isStuck  bool         // the line was left open once, and must be closed first
}

type preview struct {
	handle int
	stop   chan struct{}
}

type sentPacket struct {
	b  []byte
	at time.Time
}

func (r *reolink) introduce(digit, cid string) *reolinkSession {
	r.mu.Lock()
	defer r.mu.Unlock()
	if s := r.sessions[cid]; s != nil {
		return s
	}
	r.next++
	s := &reolinkSession{r: r, digit: digit, sid: strconv.Itoa(5000 + r.next), cid: cid, did: uint32(100 + r.next), early: map[uint32][]byte{},
		sent: map[uint32]*sentPacket{}, previews: map[uint16]*preview{}, searches: map[int]*finding{}, nonce: fmt.Sprintf("nonce-%d", r.next)}
	r.sessions[cid] = s
	return s
}

func (r *reolink) greet(u udp, tid uint32, xml string, from *net.UDPAddr) {
	r.mu.Lock()
	s := r.sessions[tag(xml, "cid")]
	r.mu.Unlock()
	if s == nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	confirm := func(way string) {
		u.WriteToUDP(helloPacket(tid, fmt.Sprintf("<D2C_CFM><sid>%s</sid><conn>%s</conn><rsp>0</rsp><cid>%s</cid><did>%d</did></D2C_CFM>", s.sid, way, s.cid, s.did)), from)
		if !s.isOpen {
			s.isOpen, s.conn, s.to, s.beatAt = true, u, from, time.Now()
			reolinkMu.Lock()
			reolinkLive++
			reolinkMu.Unlock()
			go s.run()
		}
	}
	way := tag(xml, "conn")
	switch {
	case tag(xml, "C2D_T") != "" && tag(xml, "sid") == s.sid:
		if way == "local" && strings.Contains("1567", s.digit) || way == "relay" && s.digit == "3" {
			confirm(way)
		}
	case tag(xml, "C2D_A") != "":
		if way == "map" && s.digit == "2" && tid == 777 && tag(xml, "did") == strconv.Itoa(int(s.did)) {
			confirm(way)
		}
	case tag(xml, "C2D_HB") != "":
		s.beatAt = time.Now()
	case tag(xml, "C2D_DISC") != "":
		s.close()
	}
}

// close is called with the lock held.
func (s *reolinkSession) close() {
	if !s.isOpen {
		return
	}
	s.isOpen = false
	for _, p := range s.previews {
		close(p.stop)
	}
	s.previews = map[uint16]*preview{}
	if s.looking != nil {
		close(s.looking.stop)
		s.looking = nil
	}
	s.hangUp()
	reolinkMu.Lock()
	reolinkLive--
	reolinkMu.Unlock()
}

// run resends and acknowledges, and hangs up on those who stop calling.
func (s *reolinkSession) run() {
	for range time.Tick(20 * time.Millisecond) {
		s.mu.Lock()
		if !s.isOpen {
			s.mu.Unlock()
			return
		}
		if time.Since(s.beatAt) > 4*time.Second {
			log.Print("reolink: no heartbeat, hanging up")
			s.conn.WriteToUDP(helloPacket(1, fmt.Sprintf("<D2C_DISC><cid>%s</cid><did>%d</did></D2C_DISC>", s.cid, s.did)), s.to)
			s.close()
		}
		if s.nextIn > 0 {
			s.conn.WriteToUDP(le(0x2a87cf20, s.caller(), 0, 0, s.nextIn-1, 0, 0), s.to)
		}
		for _, p := range s.sent {
			if time.Since(p.at) > 200*time.Millisecond {
				p.at = time.Now()
				s.conn.WriteToUDP(p.b, s.to)
			}
		}
		s.mu.Unlock()
	}
}

func (s *reolinkSession) caller() uint32 {
	n, _ := strconv.Atoi(s.cid)
	return uint32(n)
}

func (r *reolink) packet(b []byte) {
	if len(b) < 20 {
		return
	}
	var s *reolinkSession
	r.mu.Lock()
	for _, one := range r.sessions {
		one.mu.Lock()
		if one.isOpen && one.did == binary.LittleEndian.Uint32(b[4:]) {
			s = one
		}
		one.mu.Unlock()
	}
	r.mu.Unlock()
	if s == nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	switch binary.LittleEndian.Uint32(b) {
	case 0x2a87cf20:
		upTo, more := binary.LittleEndian.Uint32(b[16:]), b[28:]
		if len(more) > 200 {
			log.Fatal("reolink: ack too long")
		}
		if upTo == 0xffffffff {
			return
		}
		for id := range s.sent {
			if id <= upTo || int(id-upTo) <= len(more) && more[id-upTo-1] == 1 {
				delete(s.sent, id)
			}
		}
	case 0x2a87cf10:
		id := binary.LittleEndian.Uint32(b[12:])
		if id < s.nextIn {
			return
		}
		s.early[id] = b[20:]
		for s.early[s.nextIn] != nil {
			s.in = append(s.in, s.early[s.nextIn]...)
			delete(s.early, s.nextIn)
			s.nextIn++
		}
		for len(s.in) >= 20 {
			size, head := int(binary.LittleEndian.Uint32(s.in[8:])), 24
			if binary.LittleEndian.Uint16(s.in[18:]) == 0x6514 {
				head = 20
			}
			if len(s.in) < head+size {
				return
			}
			s.message(s.in[:head], s.in[head:head+size])
			s.in = s.in[head+size:]
		}
	}
}

func (s *reolinkSession) write(b []byte, isVideo bool) {
	for len(b) > 0 {
		n := min(1330, len(b))
		p := append(le(0x2a87cf10, s.caller(), 0, s.nextOut, uint32(n)), b[:n]...)
		s.sent[s.nextOut] = &sentPacket{p, time.Now()}
		s.nextOut++
		b = b[n:]
		if isVideo && rand.Intn(*loss) == 0 {
			continue // lost on the way
		}
		if isVideo && rand.Intn(*loss) == 0 {
			conn, to := s.conn, s.to
			time.AfterFunc(5*time.Millisecond, func() { conn.WriteToUDP(p, to) }) // overtaken
			continue
		}
		s.conn.WriteToUDP(p, s.to)
	}
}

func disguise(b []byte, channel byte) []byte {
	out := make([]byte, len(b))
	for i := range b {
		out[i] = b[i] ^ pattern[(int(channel)+i)%8] ^ channel
	}
	return out
}

func (s *reolinkSession) crypt(b []byte, encrypt bool) []byte {
	out, iv := make([]byte, len(b)), []byte("0123456789abcdef")
	if encrypt {
		cipher.NewCFBEncrypter(s.key, iv).XORKeyStream(out, b)
	} else {
		cipher.NewCFBDecrypter(s.key, iv).XORKeyStream(out, b)
	}
	return out
}

func (s *reolinkSession) reply(command uint32, channel, kind byte, number, code uint16, ext, body []byte, isVideo bool) {
	b := append([]byte{0xf0, 0xde, 0xbc, 0x0a}, le(command, uint32(len(ext)+len(body)))...)
	b = append(b, channel, kind)
	b = binary.LittleEndian.AppendUint16(b, number)
	b = binary.LittleEndian.AppendUint16(b, code)
	b = binary.LittleEndian.AppendUint16(b, 0)
	b = append(b, le(uint32(len(ext)))...)
	s.write(append(append(b, ext...), body...), isVideo)
}

func upperMD5(text string) string {
	sum := md5.Sum([]byte(text))
	return strings.ToUpper(hex.EncodeToString(sum[:]))
}

const xmlHead = `<?xml version="1.0" encoding="UTF-8" ?>` + "\n"

func (s *reolinkSession) message(head, body []byte) {
	command, channel, kind := binary.LittleEndian.Uint32(head[4:]), head[12], head[13]
	number, code := binary.LittleEndian.Uint16(head[14:]), binary.LittleEndian.Uint16(head[16:])
	if command == 1 && len(body) == 0 {
		if code != 0xdc12 || channel != 250 {
			log.Printf("reolink: odd greeting %x %d", code, channel)
			return
		}
		xml := xmlHead + `<body><Encryption version="1.1"><type>md5</type><nonce>` + s.nonce + `</nonce></Encryption></body>`
		s.reply(1, channel, 0, number, 0xdd12, nil, disguise([]byte(xml), channel), false)
		return
	}
	if command == 1 {
		xml := string(disguise(body, channel))
		if tag(xml, "userName") != upperMD5(*user + s.nonce)[:31] || tag(xml, "password") != upperMD5(*password + s.nonce)[:31] {
			reolinkMu.Lock()
			reolinkWrong++
			reolinkMu.Unlock()
			s.reply(1, channel, 0, number, 401, nil, nil, false)
			return
		}
		s.key, _ = aes.NewCipher([]byte(upperMD5(s.nonce + "-" + *password)[:16]))
		s.isIn = true
		reolinkMu.Lock()
		reolinkLogins++
		reolinkMu.Unlock()
		about, count := "NVR", 4
		if s.digit == "5" {
			about, count = "IPC", 1
		}
		s.reply(1, channel, 0, number, 200, nil, s.crypt([]byte(fmt.Sprintf(xmlHead+`<body><DeviceInfo version="1.1"><typeInfo>%s</typeInfo><channelNum>%d</channelNum></DeviceInfo></body>`, about, count)), true), false)
		if s.digit != "5" && s.digit != "6" {
			list := ""
			for i, name := range []string{"Porch &amp; path", "Drive", "Back garden", ""} {
				state := "connect"
				if name == "" {
					state = "none"
				}
				list += fmt.Sprintf("<ChannelInfo><channelId>%d</channelId><devName>%s</devName><uid>%s</uid><state>%s</state></ChannelInfo>", i, name, s.uid(i), state)
			}
			s.reply(145, 250, 0, 0, 0, nil, s.crypt([]byte(xmlHead+`<body><ChannelInfoList version="1.1">`+list+`</ChannelInfoList></body>`), true), false)
		}
		return
	}
	if !s.isIn {
		return
	}
	split := int(binary.LittleEndian.Uint32(head[20:]))
	ext, xml := string(s.crypt(body[:split], false)), string(s.crypt(body[split:], false))
	switch command {
	case 10, 11, 201, 202:
		if command == 202 {
			xml = string(body[split:]) // sound isn't encrypted
		}
		s.talk(command, channel, kind, number, ext, xml)
	case 199: // what each camera can do
		s.reply(199, channel, kind, number, 200, nil, s.crypt([]byte(xmlHead+`<body><Support version="1.1"><ptzMode>none</ptzMode><item><chnID>0</chnID><aitype>7</aitype><smartAI>62</smartAI></item><item><chnID>1</chnID><smartAI>2</smartAI></item><item><chnID>2</chnID></item></Support></body>`), true), false)
	case 527, 529, 531, 549, 551: // whether it can be given a rule
		s.reply(command, channel, kind, number, 400, nil, nil, false)
	case 234:
		s.reply(234, channel, kind, number, 200, nil, nil, false)
	case 3:
		names := map[string]string{"0mainStream": "101", "0subStream": "102", "1mainStream": "201", "1subStream": "202", "2mainStream": "401"}
		wanted := tag(xml, "channelId")
		stream := s.r.streams[names[wanted+tag(xml, "streamType")]]
		if stream == nil || tag(ext, "channelId") != wanted || strconv.Itoa(int(channel)) != wanted {
			s.reply(3, channel, kind, number, 400, nil, nil, false)
			return
		}
		handle, _ := strconv.Atoi(tag(xml, "handle"))
		if s.digit == "6" || s.digit == "7" {
			handle &^= 255
		}
		for other, p := range s.previews {
			if p.handle == handle && s.digit == "7" {
				s.reply(3, channel, kind, number, 430, nil, nil, false)
				return
			} else if p.handle == handle {
				close(p.stop)
				delete(s.previews, other)
			}
		}
		s.reply(3, channel, kind, number, 200, nil, nil, false)
		p := &preview{handle, make(chan struct{})}
		s.previews[number] = p
		go s.preview(stream, channel, kind, number, p.stop)
	case 4:
		if p := s.previews[number]; p != nil {
			close(p.stop)
			delete(s.previews, number)
		}
		s.reply(4, channel, kind, number, 200, nil, nil, false)
	case 44:
		names := []string{"Porch &amp; path", "Drive", "Back garden"}
		if s.digit == "5" || int(channel) >= len(names) || tag(ext, "channelId") != strconv.Itoa(int(channel)) {
			s.reply(44, channel, kind, number, 400, nil, nil, false)
			return
		}
		s.reply(44, channel, kind, number, 200, nil, s.crypt([]byte(fmt.Sprintf(xmlHead+`<body><OsdDatetime version="1.1"><channelId>%d</channelId><enable>1</enable></OsdDatetime><OsdChannelName version="1.1"><channelId>%d</channelId><name>%s</name></OsdChannelName></body>`, channel, channel, names[channel])), true), false)
	default:
		s.recordings(command, channel, kind, number, ext, xml)
	}
}

// item is one picture as it's packaged, and whether it's a whole one.
func (stream *stream) item(i int, channel byte, clock uint32, taken time.Time) ([]byte, bool) {
	var picture []byte
	isKey := false
	for _, nal := range stream.frames[i%len(stream.frames)] {
		picture = append(append(picture, 0, 0, 0, 1), nal...)
		k, _ := stream.kind(nal)
		isKey = isKey || !stream.h265 && k == 5 || stream.h265 && k >= 16 && k <= 21
	}
	magic, name, extra := uint32(0x63643130), "H264", []byte{}
	if isKey {
		magic, extra = 0x63643030, le(uint32(taken.Unix()))
	}
	if stream.h265 {
		name = "H265"
	}
	item := append(le(magic+uint32(channel%10)), name...)
	item = append(item, le(uint32(len(picture)), uint32(len(extra)), clock, 0)...)
	item = append(append(item, extra...), picture...)
	return append(item, make([]byte, (8-len(picture)%8)%8)...), isKey
}

// preview begins at a keyframe, as they do. Each picture is cut into messages.
// The start of a keyframe's are encrypted, and all of the rest.
func (s *reolinkSession) preview(stream *stream, channel, kind byte, number uint16, stop chan struct{}) {
	send := func(item []byte, isKey bool) {
		s.mu.Lock()
		defer s.mu.Unlock()
		if !s.isOpen || s.previews[number] == nil || s.previews[number].stop != stop {
			return
		}
		for len(item) > 0 {
			n := min(30000, len(item))
			part := item[:n]
			item = item[n:]
			if isKey {
				secret := min(1024, n)
				ext := fmt.Sprintf(xmlHead+`<Extension version="1.1"><binaryData>1</binaryData><channelId>%d</channelId><encryptLen>%d</encryptLen></Extension>`, channel, secret)
				s.reply(3, channel, kind, number, 0, s.crypt([]byte(ext), true), append(s.crypt(part[:secret], true), part[secret:]...), true)
			} else {
				s.reply(3, channel, kind, number, 0, nil, s.crypt(part, true), true)
			}
		}
	}
	info := make([]byte, 32)
	copy(info, le(0x31303031, 32, 640, 360))
	send(info, false)
	clock := uint32(0xffffffff - 500000) // soon wraps round
	heard := reolinkSound(s.digit == "2")
	for i := 0; ; i++ {
		if stream.isFrozen() {
			select {
			case <-stop:
				return
			case <-time.After(40 * time.Millisecond):
				i--
				continue
			}
		}
		send(stream.item(i, channel, clock, time.Now()))
		send(heard(time.Duration(i)*40*time.Millisecond), false)
		clock += 40000
		select {
		case <-stop:
			return
		case <-time.After(40 * time.Millisecond):
		}
	}
}

package main

import (
	"encoding/binary"
	"fmt"
	"io"
	"log"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Talking through cameras. On the Hikvision recorder, sound channel 1 is the
// recorder's own, 2 is camera 2's and 3 camera 4's. On the Reolink ones only the
// first camera has a speaker, and 2's line was left open by someone else.
//
// What's said has to come at the pace it's said, or it's thrown away as a camera
// would. Its length and pitch are in the stats.

var (
	talkMu  sync.Mutex
	spoken  heardVoice
	spilt   float64 // seconds of it
	talking int
)

type heardVoice struct {
	rate, samples, crossings int
	last                     int
}

func (v *heardVoice) add(sample int) {
	// Only clear swings count, so noise doesn't.
	if sample > 1000 && v.last <= 0 || sample < -1000 && v.last >= 0 {
		v.crossings++
		v.last = sample
	}
	v.samples++
}

func (v *heardVoice) seconds() float64 { return float64(v.samples) / float64(max(1, v.rate)) }
func (v *heardVoice) tone() float64    { return float64(v.crossings) / 2 / max(0.001, v.seconds()) }

// pacer says whether some sound that has just come fits in what a camera has
// room for: about a second.
type pacer struct {
	began  time.Time
	length float64
}

func (p *pacer) takes(seconds float64) bool {
	if gone := time.Since(p.began).Seconds(); p.began.IsZero() || gone > p.length {
		p.began, p.length = time.Now(), 0
	}
	if p.length+seconds-time.Since(p.began).Seconds() > 1 {
		return false
	}
	p.length += seconds
	return true
}

// spill counts sound thrown away because it came too fast to play.
func spill(seconds float64) {
	talkMu.Lock()
	spilt += seconds
	talkMu.Unlock()
}

func fromALaw(b byte) int {
	b ^= 0x55
	step, size := b>>4&7, int(b&15)<<4+8
	if step > 0 {
		size = (size + 0x100) << (step - 1)
	}
	if b&0x80 == 0 {
		return -size
	}
	return size
}

func fromMuLaw(b byte) int {
	b = ^b
	size := (int(b&15)<<3+0x84)<<(b>>4&7) - 0x84
	if b&0x80 != 0 {
		return -size
	}
	return size
}

// ---- Hikvision

var talkPath = regexp.MustCompile(`/channels/(\d)/(open|close|audioData)$`)

func talk(w http.ResponseWriter, r *http.Request) {
	if strings.HasSuffix(r.URL.Path, "/channels") {
		fmt.Fprint(w, `<?xml version="1.0" encoding="UTF-8"?><TwoWayAudioChannelList version="1.0" xmlns="http://www.hikvision.com/ver20/XMLSchema">`)
		for i, inputs := range []string{
			`<enabled>false</enabled>`,
			`<enabled>true</enabled><videoInputChannelList><videoInputChannelID>2</videoInputChannelID></videoInputChannelList>`,
			`<enabled>true</enabled><videoInputChannelList><videoInputChannelID>4</videoInputChannelID></videoInputChannelList>`,
		} {
			fmt.Fprintf(w, `<TwoWayAudioChannel version="1.0"><id>%d</id><enabled>false</enabled><audioCompressionType>%s</audioCompressionType><audioInputType>MicIn</audioInputType><associateVideoInputs>%s</associateVideoInputs></TwoWayAudioChannel>`,
				i+1, []string{"G.711ulaw", "G.711ulaw", "G.711alaw"}[i], inputs)
		}
		fmt.Fprint(w, `</TwoWayAudioChannelList>`)
		return
	}
	m := talkPath.FindStringSubmatch(r.URL.Path)
	if m == nil || r.Method != "PUT" {
		http.NotFound(w, r)
		return
	}
	switch m[2] {
	case "open":
		talkMu.Lock()
		talking++
		talkMu.Unlock()
		fmt.Fprint(w, `<?xml version="1.0" encoding="UTF-8"?><TwoWayAudioSession version="1.0"><sessionId>s77</sessionId></TwoWayAudioSession>`)
	case "close":
		talkMu.Lock()
		talking = 0
		talkMu.Unlock()
	case "audioData":
		talkMu.Lock()
		isOpen := talking > 0
		talkMu.Unlock()
		if !isOpen || r.FormValue("sessionId") != "s77" {
			http.Error(w, "not open", http.StatusForbidden)
			return
		}
		conn, in, err := w.(http.Hijacker).Hijack()
		if err != nil {
			log.Print(err)
			return
		}
		defer conn.Close()
		fmt.Fprint(conn, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
		read := map[string]func(byte) int{"2": fromMuLaw, "3": fromALaw}[m[1]]
		if read == nil {
			return
		}
		talkMu.Lock()
		spoken = heardVoice{rate: 8000}
		talkMu.Unlock()
		var pace pacer
		b := make([]byte, 320)
		for {
			if _, err := io.ReadFull(in, b); err != nil {
				return
			}
			if !pace.takes(0.04) {
				log.Print("talk: too much at once")
				spill(0.04)
				continue
			}
			talkMu.Lock()
			for _, one := range b {
				spoken.add(read(one))
			}
			talkMu.Unlock()
		}
	}
}

// ---- Reolink

type reolinkLine struct {
	number uint16
	pace   pacer
}

// hangUp is called with the lock held.
func (s *reolinkSession) hangUp() {
	if s.line == nil {
		return
	}
	s.line = nil
	talkMu.Lock()
	talking--
	talkMu.Unlock()
}

// talk is called with the lock held.
func (s *reolinkSession) talk(command uint32, channel, kind byte, number uint16, ext, xml string) {
	answer := func(code uint16, body string) {
		if body != "" {
			s.reply(command, channel, kind, number, code, nil, s.crypt([]byte(xmlHead+"<body>"+body+"</body>"), true), false)
		} else {
			s.reply(command, channel, kind, number, code, nil, nil, false)
		}
	}
	if tag(ext, "channelId") != strconv.Itoa(int(channel)) || channel != 0 {
		answer(400, "")
		return
	}
	switch command {
	case 10:
		s.isStuck = s.digit == "2"
		answer(200, `<TalkAbility version="1.1"><duplexList><duplex>FDX</duplex></duplexList><audioStreamModeList><audioStreamMode>followVideoStream</audioStreamMode><audioStreamMode>mixAudioStream</audioStreamMode></audioStreamModeList>`+
			`<audioConfigList><audioConfig><priority>0</priority><audioType>adpcm</audioType><sampleRate>16000</sampleRate><samplePrecision>16</samplePrecision><lengthPerEncoder>1024</lengthPerEncoder><soundTrack>mono</soundTrack></audioConfig></audioConfigList></TalkAbility>`)
	case 11:
		s.isStuck = false
		s.hangUp()
		answer(200, "")
	case 201:
		if s.isStuck || s.line != nil {
			answer(422, "")
			return
		}
		if tag(xml, "audioType") != "adpcm" || tag(xml, "sampleRate") != "16000" || tag(xml, "lengthPerEncoder") != "1024" || tag(xml, "duplex") != "FDX" || tag(xml, "audioStreamMode") != "followVideoStream" {
			log.Printf("reolink: odd way to talk %q", xml)
			answer(400, "")
			return
		}
		s.line = &reolinkLine{}
		talkMu.Lock()
		talking++
		spoken = heardVoice{rate: 16000}
		talkMu.Unlock()
		answer(200, "")
	case 202:
		b := []byte(xml)
		if s.line == nil || tag(ext, "binaryData") != "1" || len(b) != 528 || string(b[:4]) != "01wb" || binary.LittleEndian.Uint16(b[4:]) != 520 {
			log.Printf("reolink: talking out of turn, %d bytes", len(b))
			return
		}
		if s.line.number == 0 {
			s.line.number = number
		}
		if s.line.number != number {
			log.Print("reolink: talking with another number")
		}
		if !s.line.pace.takes(0.064) {
			log.Print("reolink: too much said at once")
			spill(0.064)
			return
		}
		value, index := int(int16(binary.LittleEndian.Uint16(b[12:]))), int(b[14])
		talkMu.Lock()
		defer talkMu.Unlock()
		for _, pair := range b[16:528] {
			for _, code := range []byte{pair & 15, pair >> 4} {
				step := adpcmSteps[index]
				change := step >> 3
				for bit := range 3 {
					if code&(4>>bit) != 0 {
						change += step >> bit
					}
				}
				if code&8 != 0 {
					change = -change
				}
				value = max(-32768, min(32767, value+change))
				index = max(0, min(88, index+adpcmTurns[code&7]))
				spoken.add(value)
			}
		}
	}
}

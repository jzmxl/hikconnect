package main

import (
	"encoding/binary"
	"io"
	"log"
	"math"
	"sync"
	"time"
)

// What every camera hears: a steady 440 Hz.

const tonePeak = 12000

func tone(i int) int { return int(tonePeak * math.Sin(2*math.Pi*440*float64(i)/8000)) }

// aac is the tone in AAC at 16,000 a second, one packet of 1024 samples at a
// time, each with a header.
var aac = sync.OnceValue(func() (packets [][]byte) {
	raw, err := media.ReadFile("media/tone.aac")
	if err != nil {
		log.Fatal(err)
	}
	for len(raw) > 7 {
		size := int(raw[3]&3)<<11 | int(raw[4])<<3 | int(raw[5]>>5)
		packets, raw = append(packets, raw[:size]), raw[size:]
	}
	return packets
})

func aLaw(sample int) byte {
	sign := byte(0x80)
	if sample < 0 {
		sign, sample = 0, -sample-1
	}
	step := 0
	for s := sample >> 8; s > 0; s >>= 1 {
		step++
	}
	size := sample >> 4
	if step > 0 {
		size = sample >> (step + 3)
	}
	return (sign | byte(step)<<4 | byte(size&15)) ^ 0x55
}

func muLaw(sample int) byte {
	sign := byte(0)
	if sample < 0 {
		sign, sample = 0x80, -sample
	}
	sample = min(sample, 32635) + 0x84
	step := 7
	for mask := 0x4000; step > 0 && sample&mask == 0; mask >>= 1 {
		step--
	}
	return ^(sign | byte(step)<<4 | byte(sample>>(step+3)&15))
}

// sound is what a Hikvision camera sends: its line in the description, and
// what's in a packet with how long that lasts and how many ticks.
func sound(channel byte) (description string, packet func(i int) ([]byte, time.Duration, uint32)) {
	squeezed := func(squeeze func(int) byte) func(i int) ([]byte, time.Duration, uint32) {
		return func(i int) ([]byte, time.Duration, uint32) {
			body := make([]byte, 320)
			for j := range body {
				body[j] = squeeze(tone(i*320 + j))
			}
			return body, 40 * time.Millisecond, 320
		}
	}
	switch channel {
	case '2':
		return "m=audio 0 RTP/AVP 0\r\n", squeezed(muLaw)
	case '4':
		return "m=audio 0 RTP/AVP 104\r\na=rtpmap:104 mpeg4-generic/16000/1\r\na=fmtp:104 profile-level-id=15; streamtype=5; mode=AAC-hbr; config=1408;SizeLength=13; IndexLength=3; IndexDeltaLength=3; Profile=1;\r\n",
			func(i int) ([]byte, time.Duration, uint32) {
				body := aac()[i%len(aac())][7:]
				head := binary.BigEndian.AppendUint16([]byte{0, 16}, uint16(len(body)<<3))
				return append(head, body...), 64 * time.Millisecond, 1024
			}
	default:
		return "m=audio 0 RTP/AVP 8\r\na=rtpmap:8 PCMA/8000\r\n", squeezed(aLaw)
	}
}

func sendSound(channel byte, conn io.Writer, out *sync.Mutex, gone <-chan struct{}) {
	_, packet := sound(channel)
	clock, next := uint32(4294960000), time.Now()
	for i := 0; ; i++ {
		body, lasts, ticks := packet(i)
		p := make([]byte, 16, 16+len(body))
		p[0], p[1], p[4], p[5] = '$', 2, 0x80, 0x88
		binary.BigEndian.PutUint16(p[2:], uint16(12+len(body)))
		binary.BigEndian.PutUint16(p[6:], uint16(65530+i))
		binary.BigEndian.PutUint32(p[8:], clock)
		out.Lock()
		_, _ = conn.Write(append(p, body...))
		out.Unlock()
		clock += ticks
		next = next.Add(lasts)
		select {
		case <-gone:
			return
		case <-time.After(time.Until(next)):
		}
	}
}

var (
	adpcmSteps = []int{7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658, 724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767}
	adpcmTurns = []int{-1, -1, -1, -1, 2, 4, 6, 8}
)

// adpcm is a Reolink packet of 1024 samples, for which it needs to know how far
// apart the last ones were.
type adpcm struct{ value, index, at int }

func (a *adpcm) packet() []byte {
	body := binary.LittleEndian.AppendUint16([]byte{0, 1, 2, 2}, uint16(int16(a.value)))
	body = append(body, byte(a.index), 0)
	for range 512 {
		var pair byte
		for half := range 2 {
			step := adpcmSteps[a.index]
			apart, code := tone(a.at)-a.value, 0
			if apart < 0 {
				apart, code = -apart, 8
			}
			change := step >> 3
			for bit, part := 4, step; bit > 0; bit, part = bit>>1, part>>1 {
				if apart >= part {
					code, apart, change = code|bit, apart-part, change+part
				}
			}
			if code&8 != 0 {
				change = -change
			}
			a.value = max(-32768, min(32767, a.value+change))
			a.index = max(0, min(88, a.index+adpcmTurns[code&7]))
			a.at++
			pair |= byte(code) << (4 * half)
		}
		body = append(body, pair)
	}
	return body
}

// reolinkSound returns what to send next once some time has gone by.
func reolinkSound(isOld bool) func(gone time.Duration) []byte {
	var old adpcm
	sent, at := 0, time.Duration(0)
	return func(gone time.Duration) (items []byte) {
		for at <= gone {
			name, body := "05wb", aac()[sent%len(aac())]
			at += 64 * time.Millisecond
			if isOld {
				name, body = "01wb", old.packet()
				at += 64 * time.Millisecond
			}
			sent++
			items = append(items, name...)
			size := uint16(len(body))
			items = binary.LittleEndian.AppendUint16(binary.LittleEndian.AppendUint16(items, size), size)
			items = append(append(items, body...), make([]byte, (8-len(body)%8)%8)...)
		}
		return items
	}
}

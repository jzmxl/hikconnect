package main

import (
	"fmt"
	"log"
	"strconv"
	"strings"
	"time"
)

// What Reolink recorders make of requests for recordings. There are files of
// five minutes, with the same gap as the other recorder's footage. Searches are
// addressed to the whole recorder, name the camera's UID, and stop at midnight.
//
// A seek stays in force and slows playing to little more than real time, which
// otherwise goes as fast as it can. Some goes on arriving after a stop.
//
// By the UID's last digit, 2 keeps no small recordings, 3 has UTC in its
// pictures, 5 can't seek, 6 plays only by time and can't find events, and 7
// can't list files.

const fileLength = 5 * time.Minute

type finding struct {
	rests bool       // between pages
	busy  bool       // with a page
	ready bool       // with it
	pages [][]string // of one that reads through everything that happened
	found []string
	page  int
	asked int
}

type looking struct {
	handle int // or the number
	name   string
	stop   chan struct{}
}

func (s *reolinkSession) uid(channel int) string {
	if s.digit == "5" || s.digit == "6" || channel > 2 {
		return ""
	}
	return fmt.Sprintf("95270000CAM%s%d", s.digit, channel)
}

func xmlTime(name string, t time.Time) string {
	return fmt.Sprintf("<%s><year>%d</year><month>%d</month><day>%d</day><hour>%d</hour><minute>%d</minute><second>%d</second></%s>",
		name, t.Year(), t.Month(), t.Day(), t.Hour(), t.Minute(), t.Second(), name)
}

func readTime(xml string) time.Time {
	n := func(name string) int { v, _ := strconv.Atoi(tag(xml, name)); return v }
	return time.Date(n("year"), time.Month(n("month")), n("day"), n("hour"), n("minute"), n("second"), 0, time.UTC)
}

func files(from, to time.Time) (found []span) {
	for t := started().Add(-72 * time.Hour); t.Before(clock()); t = t.Add(fileLength) {
		end := t.Add(fileLength)
		if now := clock(); end.After(now) {
			end = now
		}
		if recorded(t) && end.After(from) && t.Before(to) {
			found = append(found, span{t, end})
		}
	}
	return found
}

func fileID(channel int, isSmall bool, f span) string {
	return fmt.Sprintf("/mnt/sda/Mp4Record/%s/Rec%s%02d_DST%s_%s_0_0_%x.mp4", f.from.Format("2006-01-02"),
		map[bool]string{false: "M", true: "S"}[isSmall], channel, f.from.Format("20060102_150405"), f.to.Format("150405"), f.from.Unix())
}

// Something happens in the first of every three files.
func event(f span) (what string, during span, ok bool) {
	n := int(f.from.Sub(started())/fileLength) + 72*12
	if n%3 != 0 {
		return "sched", f, false
	}
	return []string{"md", "people", "vehicle", "dog_cat"}[n/3%4], span{f.from.Add(time.Minute), f.from.Add(100 * time.Second)}, true
}

// A camera with rules reports those apart, a little into what set them off.
var rules = map[string][]string{"md": {"loss"}, "people": {"crossline"}, "vehicle": {"intrude", "loitering"}, "dog_cat": {"legacy"}}

// recordings is called with the lock held.
func (s *reolinkSession) recordings(command uint32, channel, kind byte, number uint16, ext, xml string) {
	answer := func(code uint16, body string) {
		if body != "" {
			s.reply(command, channel, kind, number, code, nil, s.crypt([]byte(xmlHead+"<body>"+body+"</body>"), true), false)
		} else {
			s.reply(command, channel, kind, number, code, nil, nil, false)
		}
	}
	camera, _ := strconv.Atoi(tag(xml, "channelId"))
	if command != 144 && command != 104 && command != 145 && (tag(xml, "channelId") == "" || camera > 2 || s.digit == "5" && camera > 0) {
		answer(400, "")
		return
	}
	switch command { // who it's addressed to
	case 14, 15, 16, 7, 123, 104, 145:
		if channel != 250 || ext != "" {
			log.Printf("reolink: %d refused, addressed to %d", command, channel)
			answer(400, "")
			return
		}
	case 272, 273, 274, 143, 144:
		if tag(ext, "channelId") != strconv.Itoa(int(channel)-1) {
			log.Printf("reolink: %d refused, addressed to %d", command, channel)
			answer(400, "")
			return
		}
	}
	if (command == 14 || command == 15 || command == 272 || command == 5 || command == 143) && tag(xml, "uid") != s.uid(camera) {
		log.Printf("reolink: %d refused, UID %q", command, tag(xml, "uid"))
		answer(400, "")
		return
	}
	from, to := readTime(tag(xml, "startTime")), readTime(tag(xml, "endTime"))
	isSmall := tag(xml, "streamType") == "subStream" || tag(xml, "streamType") == "1"
	switch command {
	case 145:
		answer(400, "")
	case 104:
		answer(200, `<SystemGeneral version="1.1"><timeZone>`+strconv.Itoa(-3600**ahead)+`</timeZone>`+strings.TrimSuffix(strings.TrimPrefix(xmlTime("t", clock()), "<t>"), "</t>")+`<deviceName>NVR</deviceName></SystemGeneral>`)
	case 14, 272:
		if s.digit == "7" && command == 14 || s.digit == "6" && command == 272 || s.digit == "2" && isSmall && command == 14 {
			answer(400, "")
			return
		}
		if from.YearDay() != to.YearDay() {
			to = from
		}
		found := &finding{}
		limit := 40
		if s.digit == "1" && !strings.Contains(tag(xml, "alarmType"), "md") {
			limit = 1 // looking for something rare, it stops at the first
		}
		handle := 31 + len(s.searches)
		s.searches[handle] = found
		for _, f := range files(from, to) {
			what, during, isEvent := event(f)
			if command == 14 {
				if isEvent && camera == 0 {
					what = strings.Replace(strings.Join(append([]string{what}, rules[what]...), ", "), "intrude", "intrusion", 1)
				}
				name := fmt.Sprintf("%02d%s", camera+1, f.from.Format("20060102150405"))
				found.found = append(found.found, fmt.Sprintf(`<FileInfo><channelId>%d</channelId><name>%s</name><Id>%s</Id><fileSize>1000000</fileSize><streamType>%s</streamType><recordType>%s</recordType>%s%s</FileInfo>`,
					camera, name, fileID(camera, isSmall, f), tag(xml, "streamType"), what, xmlTime("startTime", f.from), xmlTime("endTime", f.to)))
			} else if isEvent && during.to.Before(clock()) {
				for s.digit == "2" && !from.Add(time.Duration(len(found.pages))*10*time.Minute).After(during.from) {
					found.pages = append(found.pages, nil)
				}
				add := func(what string, during span) {
					// Like a real one on a busy day, it only gets so far.
					if strings.Contains(", "+tag(xml, "alarmType")+",", ", "+what+",") && !during.to.Before(from) && !during.from.After(to) && len(found.found) < limit {
						found.found = append(found.found, fmt.Sprintf(`<alarmVideo><fileName>x</fileName><bEncrypted>0</bEncrypted><alarmType>%s</alarmType><fileId/>%s%s</alarmVideo>`,
							what, xmlTime("startTime", during.from), xmlTime("endTime", during.to)))
						if n := len(found.pages); n > 0 {
							found.pages[n-1] = append(found.pages[n-1], found.found[len(found.found)-1])
						}
					}
				}
				add(what, during)
				// Some tell of rules only if they're asked for in the second list, and
				// some only in why a file was recorded.
				if camera == 0 && s.digit != "3" || camera == 1 && s.digit == "2" {
					for _, rule := range rules[what] {
						if !strings.Contains(xml, "<i>"+rule+"</i>") {
							continue
						}
						add(rule, span{during.from.Add(20 * time.Second), during.from.Add(30 * time.Second)})
					}
				}
			}
		}
		if command == 14 {
			answer(200, fmt.Sprintf(`<FileInfoList version="1.1"><FileInfo><channelId>0</channelId><handle>%d</handle></FileInfo></FileInfoList>`, handle))
		} else {
			answer(200, fmt.Sprintf(`<findAlarmVideo version="1.1"><channelId>0</channelId><fileHandle>%d</fileHandle></findAlarmVideo>`, handle))
		}
	case 15, 273:
		handle, _ := strconv.Atoi(tag(xml, "handle") + tag(xml, "fileHandle"))
		found := s.searches[handle]
		if found == nil {
			answer(400, "")
			return
		}
		size := map[uint32]int{15: 40, 273: 30}[command]
		if s.digit == "2" && command == 273 {
			// Most pages have nothing that was asked for, and each takes a while.
			page, isLast := []string(nil), found.page >= len(found.pages)-1
			if found.page < len(found.pages) {
				page = found.pages[found.page]
			}
			found.page++
			time.AfterFunc(40*time.Millisecond, func() {
				s.mu.Lock()
				defer s.mu.Unlock()
				answer(200, fmt.Sprintf(`<alarmVideoInfo version="1.1"><channelId>0</channelId><fileHandle>%d</fileHandle><bFinished>%d</bFinished><alarmVideoList>%s</alarmVideoList></alarmVideoInfo>`,
					handle, map[bool]int{isLast: 1}[true], strings.Join(page, "")))
			})
			return
		}
		if s.digit == "3" && command == 273 && !found.ready {
			// It can only be asked for one page at a time.
			if found.busy {
				answer(400, "")
				return
			}
			found.busy = true
			time.AfterFunc(5*time.Millisecond, func() {
				s.mu.Lock()
				defer s.mu.Unlock()
				found.busy, found.ready = false, true
				s.recordings(command, channel, kind, number, ext, xml)
				found.ready = false
			})
			return
		}
		found.asked++
		if found.rests = !found.rests; command == 273 && (found.rests || s.digit == "3" && found.asked < 5) {
			// It hasn't come across any yet, but it isn't finished either.
			answer(200, fmt.Sprintf(`<alarmVideoInfo version="1.1"><channelId>0</channelId><fileHandle>%d</fileHandle><bFinished>0</bFinished><alarmVideoList></alarmVideoList></alarmVideoInfo>`, handle))
			return
		}
		page := found.found[min(found.page*size, len(found.found)):min(found.page*size+size, len(found.found))]
		found.page++
		if command == 15 && len(page) == 0 {
			answer(400, "")
		} else if command == 15 {
			answer(200, `<FileInfoList version="1.1">`+strings.Join(page, "")+`</FileInfoList>`)
		} else {
			answer(200, fmt.Sprintf(`<alarmVideoInfo version="1.1"><channelId>0</channelId><fileHandle>%d</fileHandle><bFinished>%d</bFinished><alarmVideoList>%s</alarmVideoList></alarmVideoInfo>`,
				handle, map[bool]int{found.page*size >= len(found.found): 1}[true], strings.Join(page, "")))
		}
	case 16, 274:
		answer(200, "")
	case 123:
		if s.digit == "5" {
			answer(400, "")
			return
		}
		s.seekTo = readTime(tag(xml, "seekTime"))
		answer(200, "")
	case 5:
		if number != 0 || channel <= 100 {
			log.Printf("reolink: played with number %d and handle %d", number, channel)
		}
		if s.digit == "6" || s.looking != nil {
			if s.looking != nil {
				log.Print("reolink: already playing a recording")
			}
			answer(400, "")
			return
		}
		for _, f := range files(started().Add(-100*time.Hour), clock()) {
			if fileID(camera, isSmall, f) == tag(xml, "Id") {
				speed, at := 30.0, f.from
				if s.seekTo.After(f.from) {
					at = s.seekTo
				}
				if !s.seekTo.IsZero() {
					faster, _ := strconv.Atoi(tag(xml, "playSpeed"))
					speed = 1.3 * float64(max(1, faster))
				}
				name := fmt.Sprintf("%02d%s", camera+1, f.from.Format("20060102150405"))
				s.looking = &looking{int(channel), name, make(chan struct{})}
				go s.replay(s.looking, 5, channel, kind, number, span{at, f.to}, speed)
				return
			}
		}
		answer(400, "")
	case 7:
		if s.looking == nil || s.looking.name != tag(xml, "name") {
			log.Printf("reolink: nothing called %q to stop", tag(xml, "name"))
			answer(400, "")
			return
		}
		close(s.looking.stop)
		s.looking = nil
		answer(200, "")
	case 143:
		found := files(from, to)
		if len(found) == 0 || s.looking != nil {
			answer(400, "")
			return
		}
		at, end := found[0].from, found[0].to
		if at.Before(from) {
			at = from
		}
		for _, f := range found[1:] {
			if f.from.Equal(end) {
				end = f.to
			}
		}
		if end.After(to) {
			end = to
		}
		answer(200, `<FileInfoList version="1.1"/>`)
		s.looking = &looking{int(number), "", make(chan struct{})}
		go s.replay(s.looking, 143, channel, kind, number, span{at, end}, 12)
	case 144:
		if s.looking != nil {
			close(s.looking.stop)
			s.looking = nil
		}
		answer(200, "")
	}
}

// replay begins at the whole picture nearest the time.
func (s *reolinkSession) replay(l *looking, command uint32, channel, kind byte, number uint16, during span, speed float64) {
	mu.Lock()
	played = during.from.Format(compact)
	mu.Unlock()
	const every = 40 * time.Millisecond
	i := int(during.from.Unix()*25) % len(footage.frames)
	for {
		if _, isKey := footage.item(i, 0, 0, time.Time{}); isKey {
			break
		}
		i++
		during.from = during.from.Add(every)
	}
	send := func(item []byte, isKey bool) {
		for len(item) > 0 {
			n := min(30000, len(item))
			part := item[:n]
			item = item[n:]
			s.mu.Lock()
			if s.isOpen && isKey {
				secret := min(1024, n)
				ext := fmt.Sprintf(xmlHead+`<Extension version="1.1"><binaryData>1</binaryData><channelId>0</channelId><encryptLen>%d</encryptLen></Extension>`, secret)
				s.reply(command, channel, kind, number, 200, s.crypt([]byte(ext), true), append(s.crypt(part[:secret], true), part[secret:]...), true)
			} else if s.isOpen {
				s.reply(command, channel, kind, number, 0, nil, s.crypt(part, true), true)
			}
			s.mu.Unlock()
		}
	}
	info := make([]byte, 32)
	copy(info, le(0x31303031, 32, 640, 360))
	send(info, false)
	began, micros, tail := time.Now(), uint32(5000), 0
	for n := 0; during.from.Before(during.to); n++ {
		taken := during.from
		if s.digit == "3" {
			taken = taken.Add(-time.Duration(*ahead) * time.Hour)
		}
		send(footage.item(i, 0, micros, taken))
		if n%25 == 0 {
			send(append([]byte("05wb"), append([]byte{12, 0, 12, 0}, make([]byte, 16)...)...), false)
		}
		i, micros, during.from = i+1, micros+40000, during.from.Add(every)
		time.Sleep(time.Until(began.Add(time.Duration(float64(n) * float64(every) / speed))))
		select {
		case <-l.stop:
			if tail++; tail > 5 {
				return
			}
		default:
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if command == 143 && s.isOpen {
		s.reply(command, channel, kind, number, 201, nil, nil, false)
	}
	if s.looking == l && command == 143 {
		s.looking = nil
	}
}

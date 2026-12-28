package main

import (
	"bytes"
	"context"
	"image/jpeg"
	"log"
	"sync"
	"time"
)

const (
	refreshEvery  = 20 * time.Second
	retryEvery    = 3 * time.Second // while a camera isn't answering
	defaultAspect = 16.0 / 9
)

type Streamer interface {
	Still(ctx context.Context, stream string) ([]byte, error)
	Offer(ctx context.Context, stream, sdp string) (string, error)
	KeepWarm(ctx context.Context, stream string) error
}

type still struct {
	jpeg   []byte
	taken  time.Time
	aspect float64 // the camera's true shape, 0 until known
}

// Stills keeps a recent picture of every camera, so there's something to show
// the moment the page opens.
type Stills struct {
	source Streamer
	mu     sync.RWMutex
	byID   map[int]*still
}

func NewStills(source Streamer, cameras []Camera) *Stills {
	s := &Stills{source: source, byID: map[int]*still{}}
	for _, c := range cameras {
		s.byID[c.Channel] = &still{}
	}
	return s
}

func (s *Stills) Get(channel int) (jpeg []byte, taken time.Time) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	st := s.byID[channel]
	return st.jpeg, st.taken
}

func (s *Stills) Aspect(channel int) float64 {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if a := s.byID[channel].aspect; a > 0 {
		return a
	}
	return defaultAspect
}

// Refresh takes a new still, from the full-quality stream if there's no small
// one. If that fails the old still stays, with its real age.
func (s *Stills) Refresh(ctx context.Context, channel int) error {
	raw, err := s.source.Still(ctx, streamName(channel, low))
	if err != nil {
		raw, err = s.source.Still(ctx, streamName(channel, high))
	}
	if err == nil {
		s.mu.Lock()
		s.byID[channel].jpeg, s.byID[channel].taken = raw, time.Now()
		s.mu.Unlock()
	}
	s.learnAspect(ctx, channel)
	return err
}

// learnAspect reads the camera's shape from one full-quality still. Small
// streams are often squashed to 640x480 whatever shape the camera is.
func (s *Stills) learnAspect(ctx context.Context, channel int) {
	s.mu.RLock()
	known := s.byID[channel].aspect > 0
	s.mu.RUnlock()
	if known {
		return
	}
	raw, err := s.source.Still(ctx, streamName(channel, high))
	if err != nil {
		return
	}
	size, err := jpeg.DecodeConfig(bytes.NewReader(raw))
	if err != nil || size.Height == 0 {
		return
	}
	s.mu.Lock()
	s.byID[channel].aspect = float64(size.Width) / float64(size.Height)
	s.mu.Unlock()
}

// Run keeps each camera's small stream open and its still fresh.
func (s *Stills) Run(ctx context.Context) {
	for channel := range s.byID {
		go func() {
			working := true
			for {
				tryCtx, cancel := context.WithTimeout(ctx, 30*time.Second)
				err := s.source.KeepWarm(tryCtx, streamName(channel, low))
				wait := refreshEvery
				if s.Refresh(tryCtx, channel) != nil {
					wait = retryEvery
				}
				cancel()
				// Log changes only, and without details that may hold a password.
				if ok := err == nil; ok != working && ctx.Err() == nil {
					working = ok
					if ok {
						log.Printf("channel %d: small stream is back", channel)
					} else {
						log.Printf("channel %d: no small stream; check the NVR is on, its login is right, "+
							"and this channel's sub-stream is enabled", channel)
					}
				}
				select {
				case <-ctx.Done():
					return
				case <-time.After(wait):
				}
			}
		}()
	}
}

// Cameras is a fast, dark viewer for a Hikvision NVR.
package main

import (
	"context"
	"crypto/rand"
	"errors"
	"flag"
	"fmt"
	"io/fs"
	"log"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"
)

func main() {
	log.SetFlags(log.Ltime)
	data := flag.String("data", "/data", "folder holding options.json and the session secret")
	flag.Parse()
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	if err := run(ctx, *data); err != nil {
		log.Fatal(err)
	}
}

func run(ctx context.Context, data string) error {
	o, err := LoadOptions(filepath.Join(data, "options.json"))
	if err != nil {
		return fmt.Errorf("settings: %w", err)
	}
	secret, err := sessionSecret(filepath.Join(data, "session-secret"))
	if err != nil {
		return err
	}

	// Private to this user: the config holds the NVR's login.
	private, err := os.MkdirTemp("", "cameras-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(private)
	socket := filepath.Join(private, "go2rtc.sock")
	config, err := Go2rtcConfig(o, socket)
	if err != nil {
		return err
	}
	configPath := filepath.Join(private, "go2rtc.json")
	if err := os.WriteFile(configPath, config, 0o600); err != nil {
		return err
	}

	ctx, cancel := context.WithCancelCause(ctx)
	defer cancel(nil)
	child := exec.CommandContext(ctx, "go2rtc", "-config", configPath)
	child.Stdout, child.Stderr = os.Stdout, os.Stderr
	child.Cancel = func() error { return child.Process.Signal(syscall.SIGTERM) }
	child.WaitDelay = 5 * time.Second
	if err := child.Start(); err != nil {
		return err
	}
	childDone := make(chan struct{})
	go func() {
		defer close(childDone)
		err := child.Wait()
		cancel(fmt.Errorf("go2rtc stopped: %v", err))
	}()

	streamer := NewGo2rtc(socket)
	readyCtx, readyDone := context.WithTimeout(ctx, 15*time.Second)
	err = streamer.WaitReady(readyCtx)
	readyDone()
	if err != nil {
		return fmt.Errorf("go2rtc didn't start: %w", err)
	}

	stills := NewStills(streamer, o.Cameras)
	stills.Run(ctx)
	server := &http.Server{
		Addr:              fmt.Sprintf(":%d", o.Port),
		Handler:           NewServer(o, NewAuth(secret, o.AppPassword), stills, streamer),
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       2 * time.Minute,
	}
	go func() {
		<-ctx.Done()
		closeCtx, done := context.WithTimeout(context.Background(), 3*time.Second)
		defer done()
		_ = server.Shutdown(closeCtx)
	}()
	log.Printf("ready on port %d with %d cameras", o.Port, len(o.Cameras))
	err = server.ListenAndServe()
	stopped := context.Cause(ctx)
	cancel(nil)
	<-childDone
	if !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	if !errors.Is(stopped, context.Canceled) {
		return stopped // go2rtc died; exit so the app is restarted
	}
	return nil
}

func sessionSecret(path string) ([]byte, error) {
	secret, err := os.ReadFile(path)
	if err == nil && len(secret) == 32 {
		return secret, nil
	}
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return nil, err
	}
	secret = make([]byte, 32)
	_, _ = rand.Read(secret)
	return secret, os.WriteFile(path, secret, 0o600)
}

package main

import (
	"bytes"
	"context"
	"net"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"
)

func envOf(values map[string]string) env {
	return env{getenv: func(key string) string { return values[key] }, stdout: &bytes.Buffer{}}
}

func TestResolvePicksTheCommandFromTheProgramName(t *testing.T) {
	for _, tt := range []struct {
		argv []string
		name string
		args []string
	}{
		{[]string{"/app/bin/worker"}, "worker", []string{}},
		{[]string{"/app/bin/files"}, "files", []string{}},
		{[]string{"/app/bin/healthcheck"}, "healthcheck", []string{}},
		{[]string{"thumbs"}, "serve", []string{}},
		{[]string{"thumbs", "version"}, "version", []string{}},
		{[]string{"thumbs", "worker", "extra"}, "worker", []string{"extra"}},
		{[]string{"thumbs", "unknown"}, "unknown", []string{}},
	} {
		name, args := resolve(tt.argv)
		if name != tt.name || !reflect.DeepEqual(args, tt.args) {
			t.Fatalf("resolve(%v) = %s %v", tt.argv, name, args)
		}
	}
}

func TestCommandsFailFastNamingMissingVariables(t *testing.T) {
	for _, name := range []string{"serve", "worker"} {
		err := commands[name](context.Background(), nil, envOf(nil))
		for _, variable := range []string{"REDIS_ADDR", "REDIS_PASSWORD", "FILES_URL"} {
			if err == nil || !strings.Contains(err.Error(), variable) {
				t.Fatalf("%s error = %v, want %s", name, err, variable)
			}
		}
	}
}

func TestHealthcheckExitCodeFollowsTheHealthEndpoint(t *testing.T) {
	var status atomic.Int32
	status.Store(200)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/health" {
			t.Errorf("path = %s", r.URL.Path)
		}
		w.WriteHeader(int(status.Load()))
	}))
	t.Cleanup(srv.Close)
	_, port, err := net.SplitHostPort(strings.TrimPrefix(srv.URL, "http://"))
	if err != nil {
		t.Fatal(err)
	}
	e := envOf(map[string]string{"PORT": port})
	if err := healthcheck(context.Background(), nil, e); err != nil {
		t.Fatal(err)
	}
	status.Store(503)
	if err := healthcheck(context.Background(), nil, e); err == nil {
		t.Fatal("503 passed healthcheck")
	}
	srv.Close()
	if err := healthcheck(context.Background(), nil, e); err == nil {
		t.Fatal("closed server passed healthcheck")
	}
}

func TestCommandsRejectArgumentsAndInvalidConfiguration(t *testing.T) {
	for name, command := range commands {
		if err := command(context.Background(), []string{"extra"}, envOf(nil)); err == nil {
			t.Errorf("%s accepted extra argument", name)
		}
	}
	for _, values := range []map[string]string{
		{"PORT": "0"}, {"PORT": "65536"}, {"LOG_LEVEL": "noisy"},
		{"REDIS_ADDR": "no-port", "REDIS_PASSWORD": "secret-value", "FILES_URL": "file:///tmp"},
	} {
		err := serve(context.Background(), nil, envOf(values))
		if err == nil || strings.Contains(err.Error(), "secret-value") {
			t.Fatalf("invalid configuration error = %v", err)
		}
	}
}

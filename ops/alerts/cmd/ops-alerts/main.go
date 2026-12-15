package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/fredimachado/kedgr-examples/ops/alerts/internal/inbox"
	"github.com/fredimachado/kedgr-examples/ops/alerts/internal/server"
)

var version = "dev"
var commit = "unknown"

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := run(ctx, os.Args, os.Getenv); err != nil {
		fmt.Fprintln(os.Stderr, "ops-alerts:", err)
		os.Exit(1)
	}
}

func run(ctx context.Context, args []string, getenv func(string) string) error {
	command := "serve"
	if strings.TrimSuffix(filepath.Base(args[0]), ".exe") == "healthcheck" {
		command = "healthcheck"
		args = args[1:]
	} else {
		args = args[1:]
		if len(args) > 0 {
			command, args = args[0], args[1:]
		}
	}
	if len(args) != 0 {
		return errors.New("commands take no arguments")
	}
	if command == "version" {
		fmt.Println(version, commit)
		return nil
	}
	port := getenv("PORT")
	if port == "" {
		port = "8090"
	}
	n, err := strconv.Atoi(port)
	if err != nil || n < 1 || n > 65535 {
		return errors.New("PORT must be between 1 and 65535")
	}
	switch command {
	case "healthcheck":
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://127.0.0.1:"+port+"/health", nil)
		if err != nil {
			return err
		}
		client := &http.Client{Timeout: 5 * time.Second}
		resp, err := client.Do(req)
		if err != nil {
			return fmt.Errorf("healthcheck: %w", err)
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			return fmt.Errorf("healthcheck: HTTP %d", resp.StatusCode)
		}
		return nil
	case "serve":
		token := getenv("HOOK_TOKEN")
		if len(token) < 16 {
			return errors.New("HOOK_TOKEN is required and must be at least 16 characters")
		}
		log := slog.New(slog.NewJSONHandler(os.Stdout, nil))
		srv := &http.Server{
			Addr:              ":" + port,
			Handler:           server.New(new(inbox.Inbox), token, log),
			ReadHeaderTimeout: 5 * time.Second,
			ReadTimeout:       15 * time.Second,
			WriteTimeout:      30 * time.Second,
			IdleTimeout:       60 * time.Second,
		}
		defer srv.Close()
		errc := make(chan error, 1)
		go func() { errc <- srv.ListenAndServe() }()
		select {
		case err := <-errc:
			return err
		case <-ctx.Done():
		}
		shutdown, cancel := context.WithTimeout(context.Background(), 25*time.Second)
		defer cancel()
		return srv.Shutdown(shutdown)
	default:
		return fmt.Errorf("unknown command %q; use serve, healthcheck or version", command)
	}
}

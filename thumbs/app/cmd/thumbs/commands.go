package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"time"

	"github.com/fredimachado/kedgr-examples/thumbs/app/internal/config"
	"github.com/fredimachado/kedgr-examples/thumbs/app/internal/store"
	"github.com/fredimachado/kedgr-examples/thumbs/app/internal/version"
	"github.com/redis/go-redis/v9"
)

const shutdownTimeout = 25 * time.Second
const maxBytes = 10 << 20

func newLogger(w io.Writer, level slog.Level) *slog.Logger {
	return slog.New(slog.NewJSONHandler(w, &slog.HandlerOptions{Level: level}))
}

func services(c config.Config) (redisQueue, httpFiles) {
	client := redis.NewClient(&redis.Options{Addr: c.RedisAddr, Password: c.RedisPassword, ContextTimeoutEnabled: true, DialTimeout: 2 * time.Second, ReadTimeout: 2 * time.Second, WriteTimeout: 2 * time.Second, MaxRetries: -1})
	return redisQueue{client: client}, httpFiles{baseURL: c.FilesURL, client: &http.Client{Timeout: 10 * time.Second}}
}

func serve(ctx context.Context, args []string, e env) error {
	if len(args) > 0 {
		return errors.New(usage)
	}
	c, err := config.Load(e.getenv, config.NeedRedis|config.NeedFiles)
	if err != nil {
		return err
	}
	log := newLogger(e.stdout, c.LogLevel)
	q, f := services(c)
	defer q.client.Close()
	host, err := os.Hostname()
	if err != nil {
		return err
	}
	return runHTTP(ctx, c.Port, webHandler(q, f, host, log), log)
}

func files(ctx context.Context, args []string, e env) error {
	if len(args) > 0 {
		return errors.New(usage)
	}
	c, err := config.Load(e.getenv, 0)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(c.DataDir, 0750); err != nil {
		return err
	}
	return runHTTP(ctx, c.Port, store.Handler(store.Disk{Root: c.DataDir}, maxBytes), newLogger(e.stdout, c.LogLevel))
}

func work(ctx context.Context, args []string, e env) error {
	if len(args) > 0 {
		return errors.New(usage)
	}
	c, err := config.Load(e.getenv, config.NeedRedis|config.NeedFiles)
	if err != nil {
		return err
	}
	q, f := services(c)
	defer q.client.Close()
	host, err := os.Hostname()
	if err != nil {
		return err
	}
	return runWorker(ctx, q, f, host, newLogger(e.stdout, c.LogLevel))
}

func runHTTP(ctx context.Context, port int, h http.Handler, log *slog.Logger) error {
	srv := &http.Server{Addr: fmt.Sprintf(":%d", port), Handler: h, ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 15 * time.Second, WriteTimeout: 30 * time.Second, IdleTimeout: 60 * time.Second}
	errCh := make(chan error, 1)
	go func() { errCh <- srv.ListenAndServe() }()
	log.Info("listening", "addr", srv.Addr, "version", version.Version)
	select {
	case err := <-errCh:
		return err
	case <-ctx.Done():
	}
	shutdownCtx, cancel := context.WithTimeout(context.Background(), shutdownTimeout)
	defer cancel()
	if err := srv.Shutdown(shutdownCtx); err != nil {
		srv.Close()
		return err
	}
	if err := <-errCh; !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}

func healthcheck(ctx context.Context, args []string, e env) error {
	if len(args) > 0 {
		return errors.New(usage)
	}
	c, err := config.Load(e.getenv, 0)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, "GET", fmt.Sprintf("http://127.0.0.1:%d/health", c.Port), nil)
	if err != nil {
		return err
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	io.Copy(io.Discard, io.LimitReader(res.Body, 1<<16))
	if res.StatusCode != 200 {
		return fmt.Errorf("health returned %s", res.Status)
	}
	return nil
}

func printVersion(_ context.Context, args []string, e env) error {
	if len(args) > 0 {
		return errors.New(usage)
	}
	_, err := fmt.Fprintf(e.stdout, "%s %s\n", version.Version, version.Commit)
	return err
}

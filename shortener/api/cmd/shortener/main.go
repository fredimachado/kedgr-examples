package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"github.com/exaring/otelpgx"
	"github.com/fredimachado/kedgr-examples/shortener/api/internal/dashboard"
	"github.com/fredimachado/kedgr-examples/shortener/api/internal/shortener"
	"github.com/fredimachado/kedgr-examples/shortener/api/internal/telemetry"
	"github.com/fredimachado/kedgr-examples/shortener/api/internal/version"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/redis/go-redis/extra/redisotel/v9"
	"github.com/redis/go-redis/v9"
	"go.opentelemetry.io/contrib/instrumentation/net/http/otelhttp"
)

func main() {
	if len(os.Args) > 1 && os.Args[1] == "version" {
		fmt.Println(version.Version, version.Commit)
		return
	}
	if filepath.Base(os.Args[0]) == "healthcheck" {
		os.Exit(healthcheck())
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if len(os.Args) > 1 && os.Args[1] == "import-dashboard" {
		if err := dashboard.Import(ctx); err != nil {
			slog.Error("import dashboard", "error", err)
			os.Exit(1)
		}
		return
	}
	if err := run(ctx); err != nil {
		slog.Error("shortener stopped", "error", err)
		os.Exit(1)
	}
}

func run(ctx context.Context) error {
	shutdown, err := telemetry.Setup(ctx)
	defer func() {
		flushCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		if err := shutdown(flushCtx); err != nil {
			slog.Error("telemetry shutdown", "error", err)
		}
	}()
	if err != nil {
		return err
	}
	for _, name := range []string{"DB_HOST", "DB_NAME", "DB_USER", "POSTGRES_PASSWORD", "REDIS_HOST", "REDIS_PASSWORD"} {
		if os.Getenv(name) == "" {
			return fmt.Errorf("missing environment variable %s", name)
		}
	}
	dsn := url.URL{
		Scheme:   "postgres",
		User:     url.UserPassword(os.Getenv("DB_USER"), os.Getenv("POSTGRES_PASSWORD")),
		Host:     net.JoinHostPort(os.Getenv("DB_HOST"), env("DB_PORT", "5432")),
		Path:     "/" + os.Getenv("DB_NAME"),
		RawQuery: "sslmode=disable",
	}
	cfg, err := pgxpool.ParseConfig(dsn.String())
	if err != nil {
		return errors.New("invalid database configuration")
	}
	cfg.ConnConfig.Tracer = otelpgx.NewTracer()
	db, err := pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		return err
	}
	defer db.Close()
	cache := redis.NewClient(&redis.Options{
		Addr:     net.JoinHostPort(os.Getenv("REDIS_HOST"), env("REDIS_PORT", "6379")),
		Password: os.Getenv("REDIS_PASSWORD"),
	})
	defer cache.Close()
	if err := redisotel.InstrumentTracing(cache); err != nil {
		return err
	}
	if _, err := db.Exec(ctx, `CREATE TABLE IF NOT EXISTS links (
		code text primary key, url text not null, hits bigint not null default 0,
		created_at timestamptz not null default now())`); err != nil {
		return err
	}
	if err := cache.Ping(ctx).Err(); err != nil {
		return err
	}
	handler, err := shortener.NewHandler(db, cache)
	if err != nil {
		return err
	}
	server := &http.Server{
		Addr:              ":" + env("PORT", "8080"),
		ReadHeaderTimeout: 5 * time.Second,
		Handler: otelhttp.NewHandler(handler, "shortener", otelhttp.WithSpanNameFormatter(func(_ string, r *http.Request) string {
			if r.Pattern != "" {
				return r.Pattern
			}
			return r.Method
		})),
	}
	stopped := make(chan error, 1)
	go func() { stopped <- server.ListenAndServe() }()
	slog.Info("shortener listening", "address", server.Addr)
	select {
	case err := <-stopped:
		return err
	case <-ctx.Done():
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		return server.Shutdown(shutdownCtx)
	}
}

func env(name, fallback string) string {
	if value := os.Getenv(name); value != "" {
		return value
	}
	return fallback
}

func healthcheck() int {
	client := http.Client{Timeout: 3 * time.Second}
	response, err := client.Get("http://127.0.0.1:" + env("PORT", "8080") + "/health")
	if err != nil {
		return 1
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return 1
	}
	return 0
}

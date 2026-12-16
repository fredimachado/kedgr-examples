package shortener

import (
	_ "embed"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/redis/go-redis/v9"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/metric"
)

//go:embed index.html
var indexHTML []byte

type link struct {
	Code      string    `json:"code"`
	URL       string    `json:"url"`
	Hits      int64     `json:"hits"`
	CreatedAt time.Time `json:"created_at"`
}

type server struct {
	db        *pgxpool.Pool
	cache     *redis.Client
	redirects metric.Int64Counter
}

func NewHandler(db *pgxpool.Pool, cache *redis.Client) (http.Handler, error) {
	redirects, err := otel.Meter("shortener").Int64Counter("shortener.redirects")
	if err != nil {
		return nil, err
	}
	s := &server{db: db, cache: cache, redirects: redirects}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /{$}", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Write(indexHTML)
	})
	mux.HandleFunc("GET /health", s.health)
	mux.HandleFunc("POST /api/links", s.create)
	mux.HandleFunc("GET /api/links", s.list)
	mux.HandleFunc("GET /{code}", s.redirect)
	return mux, nil
}

func (s *server) health(w http.ResponseWriter, r *http.Request) {
	if err := s.db.Ping(r.Context()); err != nil {
		http.Error(w, "postgres unavailable", http.StatusServiceUnavailable)
		return
	}
	if err := s.cache.Ping(r.Context()).Err(); err != nil {
		http.Error(w, "redis unavailable", http.StatusServiceUnavailable)
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

func (s *server) create(w http.ResponseWriter, r *http.Request) {
	var input struct {
		URL string `json:"url"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 8192)).Decode(&input); err != nil || !validURL(input.URL) {
		http.Error(w, "provide an http or https URL", http.StatusBadRequest)
		return
	}
	code := newCode()
	if _, err := s.db.Exec(r.Context(), "INSERT INTO links (code, url) VALUES ($1, $2)", code, input.URL); err != nil {
		s.fail(w, r, err)
		return
	}
	slog.InfoContext(r.Context(), "shortened link", "code", code)
	writeJSON(w, http.StatusCreated, map[string]string{"code": code, "url": input.URL, "short_url": "/" + code})
}

func (s *server) list(w http.ResponseWriter, r *http.Request) {
	rows, err := s.db.Query(r.Context(), "SELECT code, url, hits, created_at FROM links ORDER BY created_at DESC LIMIT 50")
	if err != nil {
		s.fail(w, r, err)
		return
	}
	defer rows.Close()
	links := []link{}
	for rows.Next() {
		var l link
		if err := rows.Scan(&l.Code, &l.URL, &l.Hits, &l.CreatedAt); err != nil {
			s.fail(w, r, err)
			return
		}
		links = append(links, l)
	}
	if err := rows.Err(); err != nil {
		s.fail(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, links)
}

func (s *server) redirect(w http.ResponseWriter, r *http.Request) {
	ctx := r.Context()
	code := r.PathValue("code")
	target, err := s.cache.Get(ctx, "link:"+code).Result()
	cache := "hit"
	if errors.Is(err, redis.Nil) {
		cache = "miss"
		err = s.db.QueryRow(ctx, "SELECT url FROM links WHERE code = $1", code).Scan(&target)
		if errors.Is(err, pgx.ErrNoRows) {
			http.NotFound(w, r)
			return
		}
		if err == nil {
			err = s.cache.Set(ctx, "link:"+code, target, time.Hour).Err()
		}
	}
	if err != nil {
		s.fail(w, r, err)
		return
	}
	if _, err := s.db.Exec(ctx, "UPDATE links SET hits = hits + 1 WHERE code = $1", code); err != nil {
		s.fail(w, r, err)
		return
	}
	s.redirects.Add(ctx, 1, metric.WithAttributes(attribute.String("cache", cache)))
	slog.InfoContext(ctx, "redirected link", "code", code, "cache", cache)
	w.Header().Set("X-Cache", cache)
	http.Redirect(w, r, target, http.StatusFound)
}

func (s *server) fail(w http.ResponseWriter, r *http.Request, err error) {
	slog.ErrorContext(r.Context(), "request failed", "error", err)
	http.Error(w, "internal server error", http.StatusInternalServerError)
}

func writeJSON(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(value)
}

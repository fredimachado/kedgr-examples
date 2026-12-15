package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"image"
	"io"
	"io/fs"
	"log/slog"
	"net/http"
	"strings"
	"time"

	"github.com/fredimachado/kedgr-examples/thumbs/app/internal/job"
	"github.com/fredimachado/kedgr-examples/thumbs/app/internal/store"
	"github.com/fredimachado/kedgr-examples/thumbs/app/internal/version"
)

func webHandler(q queue, f objectFiles, replica string, log *slog.Logger) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/health" && r.Method == "GET" {
			ctx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
			defer cancel()
			if err := q.Ping(ctx); err != nil {
				http.Error(w, "redis unavailable", 503)
				return
			}
			if err := f.Ping(ctx); err != nil {
				http.Error(w, "storage unavailable", 503)
				return
			}
			writeJSON(w, 200, map[string]string{"status": "ok", "replica": replica, "version": version.Version})
			return
		}
		if r.URL.Path == "/images" && r.Method == "POST" {
			r.Body = http.MaxBytesReader(w, r.Body, maxBytes)
			defer r.Body.Close()
			b, err := io.ReadAll(r.Body)
			if err != nil {
				var limit *http.MaxBytesError
				if errors.As(err, &limit) {
					http.Error(w, "image too large", 413)
				} else {
					http.Error(w, "invalid body", 400)
				}
				return
			}
			_, format, err := image.DecodeConfig(bytes.NewReader(b))
			if err != nil || (format != "png" && format != "jpeg") {
				http.Error(w, "not an image", 400)
				return
			}
			id, err := job.NewID()
			if err != nil {
				http.Error(w, "could not create image ID", 500)
				return
			}
			if err := f.Put(r.Context(), id, store.Original, bytes.NewReader(b)); err != nil {
				log.Error("store original", "error", err)
				http.Error(w, "storage unavailable", 503)
				return
			}
			s := job.Status{ID: id, State: job.Queued}
			if err := q.SetStatus(r.Context(), s); err != nil {
				log.Error("set queued status", "error", err)
				http.Error(w, "queue unavailable", 503)
				return
			}
			if err := q.Push(r.Context(), job.Job{ID: id}); err != nil {
				log.Error("enqueue image", "error", err)
				http.Error(w, "queue unavailable", 503)
				return
			}
			writeJSON(w, 202, s)
			return
		}
		if !strings.HasPrefix(r.URL.Path, "/images/") {
			http.NotFound(w, r)
			return
		}
		parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/images/"), "/")
		if !job.ValidID(parts[0]) || len(parts) > 2 || (len(parts) == 2 && parts[1] != "thumb") {
			http.Error(w, "invalid image path", 400)
			return
		}
		if r.Method != "GET" {
			w.Header().Set("Allow", "GET")
			w.WriteHeader(405)
			return
		}
		s, err := q.Status(r.Context(), parts[0])
		if errors.Is(err, fs.ErrNotExist) {
			http.NotFound(w, r)
			return
		}
		if err != nil {
			http.Error(w, "queue unavailable", 503)
			return
		}
		if len(parts) == 1 {
			writeJSON(w, 200, s)
			return
		}
		if s.State != job.Done {
			http.NotFound(w, r)
			return
		}
		body, err := f.Open(r.Context(), s.ID, store.Thumb)
		if errors.Is(err, fs.ErrNotExist) {
			http.NotFound(w, r)
			return
		}
		if err != nil {
			http.Error(w, "storage unavailable", 503)
			return
		}
		defer body.Close()
		w.Header().Set("Content-Type", "image/png")
		if _, err := io.Copy(w, body); err != nil {
			log.Error("send thumbnail", "error", err)
		}
	})
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(v)
}

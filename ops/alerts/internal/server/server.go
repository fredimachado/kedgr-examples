package server

import (
	"bytes"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"html/template"
	"io"
	"log/slog"
	"net/http"
	"time"

	"github.com/fredimachado/kedgr-examples/ops/alerts/internal/inbox"
)

const maxBody = 64 << 10

var index = template.Must(template.New("index").Parse(`<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>Ops alerts</title></head>
<body><h1>Ops alerts</h1><p>The newest 100 alerts. Restarting empties this list.</p>
<table><thead><tr><th>Received</th><th>Project</th><th>Environment</th><th>Server</th><th>Kind</th><th>Name</th><th>State</th><th>Detail</th><th>Since</th><th>Text</th></tr></thead>
<tbody>{{range .}}<tr><td>{{.Received}}</td><td>{{.Project}}</td><td>{{.Environment}}</td><td>{{.Server}}</td><td>{{.Kind}}</td><td>{{.Name}}</td><td>{{.State}}</td><td>{{.Detail}}</td><td>{{.Since}}</td><td>{{.Text}}</td></tr>{{end}}</tbody></table></body></html>`))

func New(b *inbox.Inbox, token string, log *slog.Logger) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /hook", func(w http.ResponseWriter, r *http.Request) {
		if subtle.ConstantTimeCompare([]byte(r.Header.Get("Authorization")), []byte("Bearer "+token)) != 1 {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		r.Body = http.MaxBytesReader(w, r.Body, maxBody)
		defer r.Body.Close()
		body, err := io.ReadAll(r.Body)
		if err != nil {
			var oversized *http.MaxBytesError
			if errors.As(err, &oversized) {
				http.Error(w, "body exceeds 64 KiB", http.StatusRequestEntityTooLarge)
			} else {
				http.Error(w, "cannot read body", http.StatusBadRequest)
			}
			return
		}
		object := bytes.TrimSpace(body)
		if len(object) == 0 || object[0] != '{' || !json.Valid(object) {
			http.Error(w, "body must be one JSON object", http.StatusBadRequest)
			return
		}
		// received and raw belong to the receiver, even if the sender uses those names.
		var fields map[string]json.RawMessage
		if err := json.Unmarshal(object, &fields); err != nil {
			http.Error(w, "invalid alert", http.StatusBadRequest)
			return
		}
		delete(fields, "received")
		delete(fields, "raw")
		known, err := json.Marshal(fields)
		if err != nil {
			http.Error(w, "invalid alert", http.StatusBadRequest)
			return
		}
		var a inbox.Alert
		if err := json.Unmarshal(known, &a); err != nil {
			http.Error(w, "invalid alert fields", http.StatusBadRequest)
			return
		}
		a.Received = time.Now().UTC()
		a.Raw = body
		b.Add(a)
		log.Info("alert received", "alert", a)
		w.WriteHeader(http.StatusNoContent)
	})
	mux.HandleFunc("GET /{$}", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		if err := index.Execute(w, b.List()); err != nil {
			log.Error("render alerts", "error", err)
		}
	})
	mux.HandleFunc("GET /alerts.json", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if err := json.NewEncoder(w).Encode(b.List()); err != nil {
			log.Error("write alerts", "error", err)
		}
	})
	mux.HandleFunc("GET /health", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
	})
	return mux
}

package store

import (
	"errors"
	"io"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"strings"

	"github.com/fredimachado/kedgr-examples/thumbs/app/internal/job"
)

type Kind string

const (
	Original Kind = "original"
	Thumb    Kind = "thumb"
)

type Disk struct{ Root string }

// Put receives an ID and kind already checked at the HTTP boundary.
func (d Disk) Put(id string, k Kind, r io.Reader) error {
	if err := os.MkdirAll(d.Root, 0750); err != nil {
		return err
	}
	f, err := os.CreateTemp(d.Root, ".upload-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	defer f.Close()
	if _, err := io.Copy(f, r); err != nil {
		return err
	}
	if err := f.Sync(); err != nil {
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	return os.Rename(f.Name(), filepath.Join(d.Root, id+"."+string(k)))
}

func (d Disk) Open(id string, k Kind) (io.ReadCloser, error) {
	return os.Open(filepath.Join(d.Root, id+"."+string(k)))
}

func Handler(d Disk, maxBytes int64) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/health" {
			if r.Method != http.MethodGet {
				w.Header().Set("Allow", "GET")
				w.WriteHeader(http.StatusMethodNotAllowed)
				return
			}
			w.Header().Set("Content-Type", "application/json")
			io.WriteString(w, `{"status":"ok"}`)
			return
		}
		if !strings.HasPrefix(r.URL.Path, "/objects/") {
			http.NotFound(w, r)
			return
		}
		parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/objects/"), "/")
		if len(parts) != 2 || !job.ValidID(parts[0]) || (Kind(parts[1]) != Original && Kind(parts[1]) != Thumb) {
			http.Error(w, "invalid object ID or kind", http.StatusBadRequest)
			return
		}
		id, kind := parts[0], Kind(parts[1])
		switch r.Method {
		case http.MethodPut:
			r.Body = http.MaxBytesReader(w, r.Body, maxBytes)
			defer r.Body.Close()
			if err := d.Put(id, kind, r.Body); err != nil {
				var limit *http.MaxBytesError
				if errors.As(err, &limit) {
					http.Error(w, "object too large", http.StatusRequestEntityTooLarge)
				} else {
					http.Error(w, "storage unavailable", http.StatusInternalServerError)
				}
				return
			}
			w.WriteHeader(http.StatusNoContent)
		case http.MethodGet:
			f, err := d.Open(id, kind)
			if errors.Is(err, fs.ErrNotExist) {
				http.NotFound(w, r)
				return
			}
			if err != nil {
				http.Error(w, "storage unavailable", http.StatusInternalServerError)
				return
			}
			defer f.Close()
			w.Header().Set("Content-Type", "application/octet-stream")
			io.Copy(w, f)
		default:
			w.Header().Set("Allow", "GET, PUT")
			w.WriteHeader(http.StatusMethodNotAllowed)
		}
	})
}

package store_test

import (
	"errors"
	"io"
	"io/fs"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"

	"github.com/fredimachado/kedgr-examples/thumbs/app/internal/store"
)

const id = "0123456789abcdef0123456789abcdef"

func assertEmpty(t *testing.T, root string) {
	t.Helper()
	if err := filepathWalk(root, func(entry fs.DirEntry) {
		if !entry.IsDir() {
			t.Errorf("unexpected file: %s", entry.Name())
		}
	}); err != nil {
		t.Fatal(err)
	}
}

func filepathWalk(root string, visit func(fs.DirEntry)) error {
	return fs.WalkDir(os.DirFS(root), ".", func(_ string, entry fs.DirEntry, err error) error {
		if err == nil {
			visit(entry)
		}
		return err
	})
}

func TestStoreRejectsAnIDOrKindOutsideTheGrammar(t *testing.T) {
	for _, path := range []string{"/objects/..%2Fx/original", "/objects/" + id + "/other", "/objects/" + strings.Repeat("A", 32) + "/thumb"} {
		for _, method := range []string{http.MethodPut, http.MethodGet} {
			t.Run(method+path, func(t *testing.T) {
				root := t.TempDir()
				w := httptest.NewRecorder()
				store.Handler(store.Disk{Root: root}, 1024).ServeHTTP(w, httptest.NewRequest(method, path, strings.NewReader("data")))
				if w.Code != http.StatusBadRequest {
					t.Fatalf("got %d, want 400", w.Code)
				}
				assertEmpty(t, root)
			})
		}
	}
}

func TestStorePutThenGetReturnsTheSameBytes(t *testing.T) {
	h := store.Handler(store.Disk{Root: t.TempDir()}, 1024)
	for _, kind := range []string{"original", "thumb"} {
		path := "/objects/" + id + "/" + kind
		for _, body := range []string{"first\x00bytes", "replacement"} {
			w := httptest.NewRecorder()
			h.ServeHTTP(w, httptest.NewRequest(http.MethodPut, path, strings.NewReader(body)))
			if w.Code < 200 || w.Code >= 300 {
				t.Fatalf("PUT: %d %s", w.Code, w.Body)
			}
			w = httptest.NewRecorder()
			h.ServeHTTP(w, httptest.NewRequest(http.MethodGet, path, nil))
			if w.Code != 200 || w.Body.String() != body {
				t.Fatalf("GET: %d %q", w.Code, w.Body.String())
			}
		}
	}
}

type failingReader struct{ sent bool }

func (r *failingReader) Read(p []byte) (int, error) {
	if r.sent {
		return 0, errors.New("body failed")
	}
	r.sent = true
	return copy(p, "partial"), nil
}

func TestStorePutLeavesNoPartialFileWhenTheBodyFails(t *testing.T) {
	d := store.Disk{Root: t.TempDir()}
	if err := d.Put(id, store.Original, &failingReader{}); err == nil {
		t.Fatal("Put accepted a broken body")
	}
	if f, err := d.Open(id, store.Original); !errors.Is(err, fs.ErrNotExist) {
		if f != nil {
			f.Close()
		}
		t.Fatalf("Open error = %v, want fs.ErrNotExist", err)
	}
	assertEmpty(t, d.Root)
}

func TestStoreFailedReplacementPreservesThePreviousObject(t *testing.T) {
	d := store.Disk{Root: t.TempDir()}
	if err := d.Put(id, store.Thumb, strings.NewReader("complete")); err != nil {
		t.Fatal(err)
	}
	if err := d.Put(id, store.Thumb, &failingReader{}); err == nil {
		t.Fatal("Put accepted a broken body")
	}
	f, err := d.Open(id, store.Thumb)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	got, err := io.ReadAll(f)
	if err != nil || string(got) != "complete" {
		t.Fatalf("Open = %q, %v", got, err)
	}
}

func TestStoreRefusesABodyOverTheLimit(t *testing.T) {
	for _, knownLength := range []bool{true, false} {
		d := store.Disk{Root: t.TempDir()}
		r := httptest.NewRequest(http.MethodPut, "/objects/"+id+"/original", strings.NewReader("12345"))
		if !knownLength {
			r.ContentLength = -1
		}
		w := httptest.NewRecorder()
		store.Handler(d, 4).ServeHTTP(w, r)
		if w.Code != http.StatusRequestEntityTooLarge {
			t.Fatalf("got %d, want 413", w.Code)
		}
		assertEmpty(t, d.Root)
	}
}

func TestStoreHealthMissingObjectAndMethods(t *testing.T) {
	h := store.Handler(store.Disk{Root: t.TempDir()}, 1024)
	for _, tt := range []struct {
		method, path string
		want         int
	}{
		{http.MethodGet, "/health", 200},
		{http.MethodGet, "/objects/" + id + "/thumb", 404},
		{http.MethodPost, "/objects/" + id + "/thumb", 405},
		{http.MethodGet, "/unknown", 404},
	} {
		w := httptest.NewRecorder()
		h.ServeHTTP(w, httptest.NewRequest(tt.method, tt.path, nil))
		if w.Code != tt.want {
			t.Fatalf("%s %s = %d, want %d", tt.method, tt.path, w.Code, tt.want)
		}
	}
}

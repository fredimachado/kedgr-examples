package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"image"
	"image/png"
	"io"
	"io/fs"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"reflect"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/fredimachado/kedgr-examples/thumbs/app/internal/job"
	"github.com/fredimachado/kedgr-examples/thumbs/app/internal/store"
	"github.com/fredimachado/kedgr-examples/thumbs/app/internal/version"
	"github.com/redis/go-redis/v9"
)

type fakeQueue struct {
	set     func(context.Context, job.Status) error
	get     func(context.Context, string) (job.Status, error)
	push    func(context.Context, job.Job) error
	pop     func(context.Context) (job.Job, error)
	pingErr error
}

func (q fakeQueue) SetStatus(ctx context.Context, s job.Status) error         { return q.set(ctx, s) }
func (q fakeQueue) Status(ctx context.Context, id string) (job.Status, error) { return q.get(ctx, id) }
func (q fakeQueue) Push(ctx context.Context, j job.Job) error                 { return q.push(ctx, j) }
func (q fakeQueue) Pop(ctx context.Context) (job.Job, error)                  { return q.pop(ctx) }
func (q fakeQueue) Ping(context.Context) error                                { return q.pingErr }

type fakeFiles struct {
	put     func(context.Context, string, store.Kind, io.Reader) error
	open    func(context.Context, string, store.Kind) (io.ReadCloser, error)
	pingErr error
}

func (f fakeFiles) Put(ctx context.Context, id string, k store.Kind, body io.Reader) error {
	return f.put(ctx, id, k, body)
}
func (f fakeFiles) Open(ctx context.Context, id string, k store.Kind) (io.ReadCloser, error) {
	return f.open(ctx, id, k)
}
func (f fakeFiles) Ping(context.Context) error { return f.pingErr }

func testLogger() *slog.Logger { return slog.New(slog.NewTextHandler(io.Discard, nil)) }
func imageBytes(t *testing.T) []byte {
	t.Helper()
	var b bytes.Buffer
	if err := png.Encode(&b, image.NewRGBA(image.Rect(0, 0, 1024, 512))); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func TestUploadStoresTheOriginalBeforeItEnqueues(t *testing.T) {
	var calls []string
	var id string
	body := imageBytes(t)
	f := fakeFiles{put: func(_ context.Context, gotID string, k store.Kind, r io.Reader) error {
		id = gotID
		got, err := io.ReadAll(r)
		if err != nil || !bytes.Equal(got, body) || k != store.Original || !job.ValidID(id) {
			t.Error("wrong original")
		}
		calls = append(calls, "store")
		return nil
	}}
	q := fakeQueue{
		set: func(_ context.Context, s job.Status) error {
			if s.ID != id || s.State != job.Queued {
				t.Errorf("status = %+v", s)
			}
			calls = append(calls, "status")
			return nil
		},
		push: func(_ context.Context, j job.Job) error {
			if j.ID != id {
				t.Error("queued wrong ID")
			}
			calls = append(calls, "push")
			return nil
		},
	}
	w := httptest.NewRecorder()
	webHandler(q, f, "web1", testLogger()).ServeHTTP(w, httptest.NewRequest("POST", "/images", bytes.NewReader(body)))
	if w.Code != 202 || !reflect.DeepEqual(calls, []string{"store", "status", "push"}) {
		t.Fatalf("status %d, calls %v", w.Code, calls)
	}
	var s job.Status
	if err := json.Unmarshal(w.Body.Bytes(), &s); err != nil || s.ID != id || s.State != job.Queued {
		t.Fatalf("body = %s", w.Body)
	}
}

func TestUploadAnswers503AndEnqueuesNothingWhenTheStoreFails(t *testing.T) {
	f := fakeFiles{put: func(context.Context, string, store.Kind, io.Reader) error { return errors.New("private storage error") }}
	q := fakeQueue{set: func(context.Context, job.Status) error { t.Error("set status after failed store"); return nil }, push: func(context.Context, job.Job) error { t.Error("enqueued after failed store"); return nil }}
	w := httptest.NewRecorder()
	webHandler(q, f, "web1", testLogger()).ServeHTTP(w, httptest.NewRequest("POST", "/images", bytes.NewReader(imageBytes(t))))
	if w.Code != 503 || strings.Contains(w.Body.String(), "private") {
		t.Fatalf("response = %d %s", w.Code, w.Body)
	}
}

func TestUploadAnswers503WhenTheQueueFails(t *testing.T) {
	for _, failAt := range []string{"status", "push"} {
		q := fakeQueue{
			set: func(context.Context, job.Status) error {
				if failAt == "status" {
					return errors.New("redis unavailable")
				}
				return nil
			},
			push: func(context.Context, job.Job) error {
				if failAt == "status" {
					t.Error("pushed after failed status")
				}
				return errors.New("redis unavailable")
			},
		}
		f := fakeFiles{put: func(context.Context, string, store.Kind, io.Reader) error { return nil }}
		w := httptest.NewRecorder()
		webHandler(q, f, "web1", testLogger()).ServeHTTP(w, httptest.NewRequest("POST", "/images", bytes.NewReader(imageBytes(t))))
		if w.Code != 503 {
			t.Fatalf("%s failure: %d", failAt, w.Code)
		}
	}
}

func TestHealthReportsBuildVersion(t *testing.T) {
	old := version.Version
	version.Version = "distinctive-v2"
	defer func() { version.Version = old }()
	w := httptest.NewRecorder()
	webHandler(fakeQueue{}, fakeFiles{}, "web1", testLogger()).ServeHTTP(w, httptest.NewRequest("GET", "/health", nil))
	var body map[string]string
	if err := json.Unmarshal(w.Body.Bytes(), &body); err != nil {
		t.Fatal(err)
	}
	if w.Code != 200 || body["version"] != "distinctive-v2" || body["replica"] != "web1" || body["status"] != "ok" {
		t.Fatalf("health = %d %s", w.Code, w.Body)
	}
}

func TestHealthFailsWhenEitherDependencyFails(t *testing.T) {
	for _, redisDown := range []bool{true, false} {
		q, f := fakeQueue{}, fakeFiles{}
		if redisDown {
			q.pingErr = errors.New("redis down")
		} else {
			f.pingErr = errors.New("files down")
		}
		w := httptest.NewRecorder()
		webHandler(q, f, "web1", testLogger()).ServeHTTP(w, httptest.NewRequest("GET", "/health", nil))
		if w.Code != 503 {
			t.Fatalf("health = %d", w.Code)
		}
	}
}

func TestWebReadsStatusesAndCompletedThumbnails(t *testing.T) {
	id := strings.Repeat("a", 32)
	want := job.Status{ID: id, State: job.Done, Worker: "worker1", Width: 256, Height: 128}
	q := fakeQueue{get: func(_ context.Context, got string) (job.Status, error) {
		if got != id {
			return job.Status{}, fs.ErrNotExist
		}
		return want, nil
	}}
	f := fakeFiles{open: func(_ context.Context, got string, k store.Kind) (io.ReadCloser, error) {
		if got != id || k != store.Thumb {
			t.Error("wrong thumbnail request")
		}
		return io.NopCloser(strings.NewReader("PNG bytes")), nil
	}}
	h := webHandler(q, f, "web1", testLogger())
	for _, path := range []string{"/images/" + id, "/images/" + id + "/thumb"} {
		w := httptest.NewRecorder()
		h.ServeHTTP(w, httptest.NewRequest("GET", path, nil))
		if w.Code != 200 {
			t.Fatalf("GET %s: %d", path, w.Code)
		}
		if strings.HasSuffix(path, "/thumb") && (w.Header().Get("Content-Type") != "image/png" || w.Body.String() != "PNG bytes") {
			t.Fatalf("thumbnail = %s", w.Body)
		}
		if !strings.HasSuffix(path, "/thumb") {
			var got job.Status
			if err := json.NewDecoder(w.Body).Decode(&got); err != nil {
				t.Fatalf("decode status: %v", err)
			}
			if got != want {
				t.Fatalf("status = %+v, want %+v", got, want)
			}
		}
	}
	q.get = func(context.Context, string) (job.Status, error) { return job.Status{ID: id, State: job.Queued}, nil }
	w := httptest.NewRecorder()
	webHandler(q, f, "web1", testLogger()).ServeHTTP(w, httptest.NewRequest("GET", "/images/"+id+"/thumb", nil))
	if w.Code != 404 {
		t.Fatalf("queued thumbnail: %d", w.Code)
	}
}

func TestWebRejectsMalformedIDsBeforeQueueLookup(t *testing.T) {
	for _, path := range []string{"/images/not-an-id", "/images/not-an-id/thumb"} {
		t.Run(path, func(t *testing.T) {
			lookups := 0
			q := fakeQueue{get: func(context.Context, string) (job.Status, error) {
				lookups++
				return job.Status{}, fs.ErrNotExist
			}}
			w := httptest.NewRecorder()
			webHandler(q, fakeFiles{}, "web1", testLogger()).ServeHTTP(w, httptest.NewRequest("GET", path, nil))
			if w.Code != 400 || lookups != 0 {
				t.Fatalf("GET %s: status=%d, queue lookups=%d; want 400 and no lookup", path, w.Code, lookups)
			}
		})
	}
}

func TestWebRejectsBadInputAndUnknownIDs(t *testing.T) {
	q := fakeQueue{get: func(context.Context, string) (job.Status, error) { return job.Status{}, fs.ErrNotExist }}
	h := webHandler(q, fakeFiles{}, "web1", testLogger())
	for _, tt := range []struct {
		method, path, body string
		want               int
	}{
		{"POST", "/images", "text", 400},
		{"POST", "/images", strings.Repeat("x", (10<<20)+1), 413},
		{"GET", "/images/../x", "", 400},
		{"GET", "/images/" + strings.Repeat("b", 32), "", 404},
	} {
		w := httptest.NewRecorder()
		h.ServeHTTP(w, httptest.NewRequest(tt.method, tt.path, strings.NewReader(tt.body)))
		if w.Code != tt.want {
			t.Fatalf("%s %s = %d, want %d", tt.method, tt.path, w.Code, tt.want)
		}
	}
}

type workerRun struct {
	cancel context.CancelFunc
	done   chan struct{}
	err    error
}

func startTestWorker(t *testing.T, q queue, f objectFiles) *workerRun {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	r := &workerRun{cancel: cancel, done: make(chan struct{})}
	go func() { r.err = runWorker(ctx, q, f, "worker1", testLogger()); close(r.done) }()
	t.Cleanup(func() {
		cancel()
		select {
		case <-r.done:
		case <-time.After(15 * time.Second):
			t.Error("worker did not stop")
		}
	})
	return r
}
func await[T any](t *testing.T, ch <-chan T) T {
	t.Helper()
	select {
	case value := <-ch:
		return value
	case <-time.After(15 * time.Second):
		t.Fatal("worker event did not arrive")
		var zero T
		return zero
	}
}

func TestWorkerFinishesTheJobInHandOnShutdown(t *testing.T) {
	id := strings.Repeat("c", 32)
	var pops atomic.Int32
	statuses := make(chan job.Status, 1)
	q := fakeQueue{pop: func(ctx context.Context) (job.Job, error) {
		if pops.Add(1) == 1 {
			return job.Job{ID: id}, nil
		}
		<-ctx.Done()
		return job.Job{}, ctx.Err()
	}, set: func(_ context.Context, s job.Status) error { statuses <- s; return nil }}
	entered, release := make(chan struct{}), make(chan struct{})
	var releaseOnce sync.Once
	t.Cleanup(func() { releaseOnce.Do(func() { close(release) }) })
	var stored atomic.Bool
	body := imageBytes(t)
	f := fakeFiles{
		open: func(context.Context, string, store.Kind) (io.ReadCloser, error) {
			return io.NopCloser(bytes.NewReader(body)), nil
		},
		put: func(ctx context.Context, _ string, _ store.Kind, r io.Reader) error {
			close(entered)
			<-release
			if err := ctx.Err(); err != nil {
				return err
			}
			_, err := io.Copy(io.Discard, r)
			stored.Store(err == nil)
			return err
		},
	}
	r := startTestWorker(t, q, f)
	await(t, entered)
	r.cancel()
	releaseOnce.Do(func() { close(release) })
	await(t, r.done)
	s := await(t, statuses)
	if r.err != nil || !stored.Load() || pops.Load() != 1 || s.State != job.Done {
		t.Fatalf("err=%v stored=%v pops=%d status=%+v", r.err, stored.Load(), pops.Load(), s)
	}
}

func TestWorkerRecordsAFixedErrorForABadOriginal(t *testing.T) {
	statuses := make(chan job.Status, 1)
	var once atomic.Bool
	q := fakeQueue{pop: func(ctx context.Context) (job.Job, error) {
		if !once.Swap(true) {
			return job.Job{ID: strings.Repeat("d", 32)}, nil
		}
		<-ctx.Done()
		return job.Job{}, ctx.Err()
	}, set: func(_ context.Context, s job.Status) error { statuses <- s; return nil }}
	f := fakeFiles{open: func(context.Context, string, store.Kind) (io.ReadCloser, error) {
		return io.NopCloser(strings.NewReader("bad original")), nil
	}}
	startTestWorker(t, q, f)
	s := await(t, statuses)
	if s.State != job.Failed || s.Error != "not an image" || s.Worker != "worker1" {
		t.Fatalf("status = %+v", s)
	}
}

type observedQueue struct {
	queue
	completed chan job.Status
}

func (q observedQueue) SetStatus(ctx context.Context, s job.Status) error {
	if err := q.queue.SetStatus(ctx, s); err != nil {
		return err
	}
	if s.State == job.Done || s.State == job.Failed {
		q.completed <- s
	}
	return nil
}

func TestWorkerMakesAThumbnailEndToEnd(t *testing.T) {
	addr := os.Getenv("TEST_REDIS_ADDR")
	if addr == "" {
		t.Skip("set TEST_REDIS_ADDR to a disposable Redis server")
	}
	client := redis.NewClient(&redis.Options{Addr: addr, Password: os.Getenv("TEST_REDIS_PASSWORD"), ContextTimeoutEnabled: true})
	t.Cleanup(func() { client.Close() })
	if err := client.Ping(context.Background()).Err(); err != nil {
		t.Fatal(err)
	}
	id, err := job.NewID()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { client.Del(context.Background(), job.StatusKey(id)) })
	q := observedQueue{queue: redisQueue{client: client}, completed: make(chan job.Status, 1)}
	thumbArrived := make(chan struct{})
	disk := store.Handler(store.Disk{Root: t.TempDir()}, 10<<20)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		disk.ServeHTTP(w, r)
		if r.Method == "PUT" && strings.HasSuffix(r.URL.Path, "/thumb") {
			close(thumbArrived)
		}
	}))
	t.Cleanup(srv.Close)
	f := httpFiles{baseURL: srv.URL, client: srv.Client()}
	if err := f.Put(context.Background(), id, store.Original, bytes.NewReader(imageBytes(t))); err != nil {
		t.Fatal(err)
	}
	if err := q.SetStatus(context.Background(), job.Status{ID: id, State: job.Queued}); err != nil {
		t.Fatal(err)
	}
	if err := q.Push(context.Background(), job.Job{ID: id}); err != nil {
		t.Fatal(err)
	}
	r := startTestWorker(t, q, f)
	await(t, thumbArrived)
	s := await(t, q.completed)
	r.cancel()
	await(t, r.done)
	if r.err != nil || s.State != job.Done || s.Worker != "worker1" || s.Width != 256 || s.Height != 128 {
		t.Fatalf("result = %+v, %v", s, r.err)
	}
	persisted, err := q.Status(context.Background(), id)
	if err != nil || persisted != s {
		t.Fatalf("persisted = %+v, %v", persisted, err)
	}
	thumb, err := f.Open(context.Background(), id, store.Thumb)
	if err != nil {
		t.Fatal(err)
	}
	defer thumb.Close()
	cfg, err := png.DecodeConfig(thumb)
	if err != nil || cfg.Width != 256 || cfg.Height != 128 {
		t.Fatalf("PNG = %+v, %v", cfg, err)
	}
}

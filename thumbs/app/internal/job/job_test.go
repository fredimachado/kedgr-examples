package job_test

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/fredimachado/kedgr-examples/thumbs/app/internal/job"
)

func TestValidIDAcceptsOnly32LowercaseHex(t *testing.T) {
	for _, tt := range []struct {
		id   string
		want bool
	}{
		{strings.Repeat("a", 32), true},
		{"0123456789abcdef0123456789abcdef", true},
		{"..", false},
		{strings.Repeat("A", 32), false},
		{strings.Repeat("a", 31), false},
		{strings.Repeat("a", 33), false},
		{strings.Repeat("g", 32), false},
		{strings.Repeat("a", 31) + "/", false},
	} {
		t.Run(tt.id, func(t *testing.T) {
			if got := job.ValidID(tt.id); got != tt.want {
				t.Fatalf("ValidID(%q) = %v, want %v", tt.id, got, tt.want)
			}
		})
	}
}

func TestNewIDProducesDistinctValidIDs(t *testing.T) {
	seen := map[string]bool{}
	for range 100 {
		id, err := job.NewID()
		if err != nil {
			t.Fatal(err)
		}
		if !job.ValidID(id) || seen[id] {
			t.Fatalf("invalid or repeated ID %q", id)
		}
		seen[id] = true
	}
}

func TestQueueAndStatusWireFormat(t *testing.T) {
	if job.QueueKey != "thumbs:jobs" || job.StatusKey("abc") != "thumbs:status:abc" {
		t.Fatal("unexpected Redis keys")
	}
	for _, tt := range []struct {
		value any
		want  string
	}{
		{job.Job{ID: "abc"}, `{"id":"abc"}`},
		{job.Status{ID: "abc", State: job.Queued}, `{"id":"abc","state":"queued"}`},
		{job.Status{ID: "abc", State: job.Done, Worker: "worker1", Width: 256, Height: 128}, `{"id":"abc","state":"done","worker":"worker1","width":256,"height":128}`},
		{job.Status{ID: "abc", State: job.Failed, Error: "not an image"}, `{"id":"abc","state":"failed","error":"not an image"}`},
	} {
		got, err := json.Marshal(tt.value)
		if err != nil {
			t.Fatal(err)
		}
		if string(got) != tt.want {
			t.Fatalf("got %s, want %s", got, tt.want)
		}
	}
}

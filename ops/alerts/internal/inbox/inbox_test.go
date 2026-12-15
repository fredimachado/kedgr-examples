package inbox

import (
	"encoding/json"
	"fmt"
	"sync"
	"testing"
)

func TestInboxKeepsOnlyTheNewestHundred(t *testing.T) {
	var b Inbox
	for i := 0; i < 105; i++ {
		b.Add(Alert{Name: fmt.Sprint(i)})
	}
	got := b.List()
	if len(got) != Capacity || got[0].Name != "104" || got[99].Name != "5" {
		t.Fatalf("unexpected retained alerts: %v", got)
	}
}

func TestInboxCopiesAlerts(t *testing.T) {
	var b Inbox
	a := Alert{Name: "original", Raw: json.RawMessage(`{"kind":"test"}`)}
	b.Add(a)
	a.Raw[2] = 'X'
	got := b.List()
	got[0].Name = "changed"
	got[0].Raw[2] = 'Y'
	if next := b.List(); next[0].Name != "original" || string(next[0].Raw) != `{"kind":"test"}` {
		t.Fatalf("inbox shares mutable data: %v", next)
	}
}

func TestInboxSupportsConcurrentReadersAndWriters(t *testing.T) {
	var b Inbox
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Go(func() {
			for j := 0; j < 100; j++ {
				b.Add(Alert{Name: "alert"})
				b.List()
			}
		})
	}
	wg.Wait()
	if len(b.List()) != Capacity {
		t.Fatal("inbox did not retain its capacity")
	}
}

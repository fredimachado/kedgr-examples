package inbox

import (
	"encoding/json"
	"sync"
	"time"
)

type Alert struct {
	Received    time.Time       `json:"received"`
	Project     string          `json:"project"`
	Environment string          `json:"environment"`
	Server      string          `json:"server"`
	Kind        string          `json:"kind"`
	Name        string          `json:"name"`
	State       string          `json:"state"`
	Detail      string          `json:"detail"`
	Since       string          `json:"since"`
	Text        string          `json:"text"`
	Raw         json.RawMessage `json:"raw"`
}

const Capacity = 100

// Inbox's zero value is ready to use. The ring owns every stored Raw buffer.
type Inbox struct {
	mu          sync.Mutex
	alerts      [Capacity]Alert
	next, count int
}

func (b *Inbox) Add(a Alert) {
	b.mu.Lock()
	defer b.mu.Unlock()
	a.Raw = append(json.RawMessage(nil), a.Raw...)
	b.alerts[b.next] = a
	b.next = (b.next + 1) % Capacity
	if b.count < Capacity {
		b.count++
	}
}

func (b *Inbox) List() []Alert {
	b.mu.Lock()
	defer b.mu.Unlock()
	result := make([]Alert, b.count)
	for i := range result {
		result[i] = b.alerts[(b.next-1-i+Capacity)%Capacity]
		result[i].Raw = append(json.RawMessage(nil), result[i].Raw...)
	}
	return result
}

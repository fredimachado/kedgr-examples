package job

import (
	"crypto/rand"
	"encoding/hex"
)

const QueueKey = "thumbs:jobs"

func StatusKey(id string) string { return "thumbs:status:" + id }

type Job struct {
	ID string `json:"id"`
}

type State string

const (
	Queued State = "queued"
	Done   State = "done"
	Failed State = "failed"
)

type Status struct {
	ID     string `json:"id"`
	State  State  `json:"state"`
	Worker string `json:"worker,omitempty"`
	Width  int    `json:"width,omitempty"`
	Height int    `json:"height,omitempty"`
	Error  string `json:"error,omitempty"`
}

func NewID() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	return hex.EncodeToString(b[:]), nil
}

func ValidID(s string) bool {
	if len(s) != 32 {
		return false
	}
	for _, c := range s {
		if !(c >= 'a' && c <= 'f' || c >= '0' && c <= '9') {
			return false
		}
	}
	return true
}

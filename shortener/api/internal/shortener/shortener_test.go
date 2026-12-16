package shortener

import (
	"strings"
	"testing"
)

func TestNewCodeIsSixBase62Chars(t *testing.T) {
	for range 1000 {
		code := newCode()
		if len(code) != 6 {
			t.Fatalf("code %q has length %d, want 6", code, len(code))
		}
		for _, c := range code {
			if !strings.ContainsRune("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz", c) {
				t.Fatalf("code %q contains non-base62 character %q", code, c)
			}
		}
	}
}

func TestValidURL(t *testing.T) {
	for _, tc := range []struct {
		url  string
		want bool
	}{
		{"https://example.com/x", true},
		{"http://a.b", true},
		{"ftp://x", false},
		{"example.com", false},
		{"", false},
	} {
		if got := validURL(tc.url); got != tc.want {
			t.Errorf("validURL(%q) = %v, want %v", tc.url, got, tc.want)
		}
	}
}

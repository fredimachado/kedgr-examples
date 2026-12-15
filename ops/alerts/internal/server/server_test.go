package server

import (
	"bytes"
	"encoding/json"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/fredimachado/kedgr-examples/ops/alerts/internal/inbox"
)

const token = "test-token-123456789"

func setup() (*inbox.Inbox, http.Handler, *bytes.Buffer) {
	b := new(inbox.Inbox)
	logs := new(bytes.Buffer)
	return b, New(b, token, slog.New(slog.NewJSONHandler(logs, nil))), logs
}

func request(h http.Handler, method, path, body, auth string) *httptest.ResponseRecorder {
	r := httptest.NewRequest(method, path, strings.NewReader(body))
	r.Header.Set("Authorization", auth)
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	return w
}

func TestHookRejectsAMissingOrWrongToken(t *testing.T) {
	for _, auth := range []string{"", "Bearer wrong", "Bearer " + token + "x", "Bearer " + strings.Repeat("x", len(token))} {
		b, h, logs := setup()
		w := request(h, "POST", "/hook", `{}`, auth)
		if w.Code != 401 || len(b.List()) != 0 || logs.Len() != 0 {
			t.Fatalf("auth %q: status=%d alerts=%v logs=%s", auth, w.Code, b.List(), logs)
		}
	}
}

func TestHookStoresAnAlertAndListsNewestFirst(t *testing.T) {
	b, h, logs := setup()
	before := time.Now()
	body := `{"project":"todo","environment":"prod","server":"host","kind":"check","name":"probe:site","state":"critical","detail":"HTTP 503","since":"2026-11-19T10:00:00Z","text":"site down","received":"2000-01-01T00:00:00Z"}`
	for _, payload := range []string{body, `{"kind":"test","name":"second"}`} {
		if w := request(h, "POST", "/hook", payload, "Bearer "+token); w.Code != 204 {
			t.Fatalf("status=%d body=%s", w.Code, w.Body)
		}
	}
	w := request(h, "GET", "/alerts.json", "", "")
	var got []inbox.Alert
	if w.Code != 200 || json.Unmarshal(w.Body.Bytes(), &got) != nil || len(got) != 2 {
		t.Fatalf("status=%d body=%s", w.Code, w.Body)
	}
	a := got[1]
	if got[0].Name != "second" || a.Project != "todo" || a.Environment != "prod" || a.Server != "host" || a.Kind != "check" || a.Name != "probe:site" || a.State != "critical" || a.Detail != "HTTP 503" || a.Since != "2026-11-19T10:00:00Z" || a.Text != "site down" || a.Received.Before(before) || a.Received.After(time.Now()) {
		t.Fatalf("unexpected alerts: %+v", got)
	}
	lines := strings.Split(strings.TrimSpace(logs.String()), "\n")
	if len(lines) != 2 {
		t.Fatalf("wanted one log line per alert: %s", logs)
	}
	for _, line := range lines {
		if !json.Valid([]byte(line)) || strings.Contains(line, token) {
			t.Fatalf("invalid log: %s", line)
		}
	}
	if len(b.List()) != 2 {
		t.Fatal("alerts were not stored")
	}
}

func TestHookKeepsUnknownFieldsInRaw(t *testing.T) {
	b, h, _ := setup()
	body := " {\n\"kind\":\"test\",\"future\":{\"value\":42},\"raw\":\"untrusted\"} \n"
	w := request(h, "POST", "/hook", body, "Bearer "+token)
	if w.Code != 204 || len(b.List()) != 1 || string(b.List()[0].Raw) != body {
		t.Fatalf("status=%d alerts=%+v", w.Code, b.List())
	}
}

func TestHookRefusesAnArrayTwoObjectsAndAnOversizedBody(t *testing.T) {
	for _, tc := range []struct {
		body   string
		status int
	}{
		{`[]`, 400}, {`{} {}`, 400}, {strings.Repeat(" ", 65536) + `{}`, 413},
		{`null`, 400}, {`true`, 400}, {`{`, 400}, {`{"kind":42}`, 400}, {``, 400},
	} {
		b, h, logs := setup()
		w := request(h, "POST", "/hook", tc.body, "Bearer "+token)
		if w.Code != tc.status || len(b.List()) != 0 || logs.Len() != 0 {
			t.Fatalf("body length %d: status=%d want=%d alerts=%v", len(tc.body), w.Code, tc.status, b.List())
		}
	}
	_, h, _ := setup()
	if w := request(h, "POST", "/hook", `{"text":"`+strings.Repeat("x", 65525)+`"}`, "Bearer "+token); w.Code != 204 {
		t.Fatalf("exactly 64 KiB should pass: %d %s", w.Code, w.Body)
	}
}

func TestIndexEscapesAlertText(t *testing.T) {
	_, h, _ := setup()
	request(h, "POST", "/hook", `{"text":"<script>x</script>"}`, "Bearer "+token)
	w := request(h, "GET", "/", "", "")
	if w.Code != 200 || !strings.Contains(w.Body.String(), "&lt;script&gt;x&lt;/script&gt;") || strings.Contains(w.Body.String(), "<script>") {
		t.Fatalf("status=%d body=%s", w.Code, w.Body)
	}
}

func TestReadEndpointsAndMethods(t *testing.T) {
	_, h, _ := setup()
	if w := request(h, "GET", "/alerts.json", "", ""); w.Code != 200 || strings.TrimSpace(w.Body.String()) != "[]" {
		t.Fatalf("empty inbox: %d %s", w.Code, w.Body)
	}
	for _, tc := range []struct {
		method, path string
		status       int
	}{
		{"GET", "/health", 200}, {"GET", "/missing", 404}, {"GET", "/hook", 405}, {"POST", "/alerts.json", 405},
	} {
		if w := request(h, tc.method, tc.path, "", ""); w.Code != tc.status {
			t.Fatalf("%s %s: %d", tc.method, tc.path, w.Code)
		}
	}
}

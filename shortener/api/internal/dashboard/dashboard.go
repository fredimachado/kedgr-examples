package dashboard

import (
	"bytes"
	"context"
	_ "embed"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"
)

//go:embed shortener-dashboard.json
var definition []byte

func Import(ctx context.Context) error {
	endpoint := os.Getenv("OTEL_EXPORTER_OTLP_ENDPOINT")
	if endpoint == "" {
		fmt.Println("dashboard skipped: OTEL_EXPORTER_OTLP_ENDPOINT is empty")
		return nil
	}
	base := strings.TrimRight(endpoint, "/") + "/dashboards"
	name, value, ok := strings.Cut(os.Getenv("OTEL_EXPORTER_OTLP_HEADERS"), "=")
	if !ok {
		return fmt.Errorf("expected OTEL_EXPORTER_OTLP_HEADERS as name=value")
	}
	value, err := url.PathUnescape(value)
	if err != nil {
		return fmt.Errorf("decode OTLP header: %w", err)
	}
	ctx, cancel := context.WithTimeout(ctx, 60*time.Second)
	defer cancel()
	client := &http.Client{Timeout: 5 * time.Second}
	request := func(method string, body []byte) ([]byte, error) {
		req, err := http.NewRequestWithContext(ctx, method, base, bytes.NewReader(body))
		if err != nil {
			return nil, err
		}
		req.Header.Set(name, value)
		req.Header.Set("Content-Type", "application/json")
		var resp *http.Response
		for {
			resp, err = client.Do(req)
			if err == nil || method != http.MethodGet {
				break
			}
			select {
			case <-ctx.Done():
				return nil, fmt.Errorf("wait for OpenObserve: %w", err)
			case <-time.After(time.Second):
			}
		}
		if err != nil {
			return nil, err
		}
		defer resp.Body.Close()
		data, err := io.ReadAll(resp.Body)
		if err != nil {
			return nil, err
		}
		if resp.StatusCode < 200 || resp.StatusCode >= 300 {
			return nil, fmt.Errorf("OpenObserve %s: %s: %s", method, resp.Status, data)
		}
		return data, nil
	}
	data, err := request(http.MethodGet, nil)
	if err != nil {
		return err
	}
	var list struct {
		Dashboards []struct {
			Title string `json:"title"`
		} `json:"dashboards"`
	}
	if err := json.Unmarshal(data, &list); err != nil {
		return fmt.Errorf("decode dashboard list: %w", err)
	}
	for _, item := range list.Dashboards {
		if item.Title == "Shortener" {
			fmt.Println("dashboard exists")
			return nil
		}
	}
	if _, err := request(http.MethodPost, definition); err != nil {
		return err
	}
	fmt.Println("dashboard created")
	return nil
}

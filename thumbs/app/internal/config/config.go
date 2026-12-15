package config

import (
	"fmt"
	"log/slog"
	"net"
	"net/url"
	"strconv"
	"strings"
)

type Needs uint8

const (
	NeedRedis Needs = 1 << iota
	NeedFiles
)

type Config struct {
	Port          int
	LogLevel      slog.Level
	RedisAddr     string
	RedisPassword string
	FilesURL      string
	DataDir       string
}

// Load reports invalid settings by name without exposing their values.
func Load(getenv func(string) string, needs Needs) (Config, error) {
	c := Config{Port: 8080, DataDir: "/data"}
	var problems []string
	if s := strings.TrimSpace(getenv("PORT")); s != "" {
		port, err := strconv.Atoi(s)
		if err != nil || port < 1 || port > 65535 {
			problems = append(problems, "PORT must be from 1 to 65535")
		} else {
			c.Port = port
		}
	}
	if s := strings.TrimSpace(getenv("LOG_LEVEL")); s != "" {
		if err := c.LogLevel.UnmarshalText([]byte(s)); err != nil {
			problems = append(problems, "LOG_LEVEL must be debug, info, warn or error")
		}
	}
	if s := getenv("DATA_DIR"); s != "" {
		c.DataDir = s
	}
	if needs&NeedRedis != 0 {
		c.RedisAddr = strings.TrimSpace(getenv("REDIS_ADDR"))
		host, port, err := net.SplitHostPort(c.RedisAddr)
		n, portErr := strconv.Atoi(port)
		if err != nil || host == "" || portErr != nil || n < 1 || n > 65535 {
			problems = append(problems, "REDIS_ADDR must be host:port")
		}
		c.RedisPassword = getenv("REDIS_PASSWORD")
		if c.RedisPassword == "" {
			problems = append(problems, "REDIS_PASSWORD is required")
		}
	}
	if needs&NeedFiles != 0 {
		c.FilesURL = strings.TrimRight(strings.TrimSpace(getenv("FILES_URL")), "/")
		u, err := url.Parse(c.FilesURL)
		if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" {
			problems = append(problems, "FILES_URL must be an HTTP or HTTPS URL")
		}
	}
	if len(problems) != 0 {
		return Config{}, fmt.Errorf("%s", strings.Join(problems, "; "))
	}
	return c, nil
}

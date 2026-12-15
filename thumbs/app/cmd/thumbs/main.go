package main

import (
	"context"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
)

const usage = "usage: thumbs [serve | worker | files | healthcheck | version]"

var commands = map[string]func(ctx context.Context, args []string, env env) error{
	"serve":       serve,
	"worker":      work,
	"files":       files,
	"healthcheck": healthcheck,
	"version":     printVersion,
}

type env struct {
	getenv func(string) string
	stdout io.Writer
}

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	name, args := resolve(os.Args)
	run, ok := commands[name]
	if !ok {
		fmt.Fprintln(os.Stderr, usage)
		os.Exit(2)
	}
	if err := run(ctx, args, env{getenv: os.Getenv, stdout: os.Stdout}); err != nil {
		fmt.Fprintf(os.Stderr, "%s: %v\n", name, err)
		os.Exit(1)
	}
}

func resolve(argv []string) (string, []string) {
	base := strings.TrimSuffix(filepath.Base(argv[0]), ".exe")
	if _, ok := commands[base]; ok {
		return base, argv[1:]
	}
	if len(argv) > 1 && !strings.HasPrefix(argv[1], "-") {
		return argv[1], argv[2:]
	}
	return "serve", argv[1:]
}

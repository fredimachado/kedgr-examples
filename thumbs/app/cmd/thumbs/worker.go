package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"log/slog"

	"github.com/fredimachado/kedgr-examples/thumbs/app/internal/job"
	"github.com/fredimachado/kedgr-examples/thumbs/app/internal/scale"
	"github.com/fredimachado/kedgr-examples/thumbs/app/internal/store"
	"github.com/redis/go-redis/v9"
)

func runWorker(ctx context.Context, q queue, f objectFiles, worker string, log *slog.Logger) error {
	for ctx.Err() == nil {
		j, err := q.Pop(ctx)
		if err != nil && ctx.Err() != nil {
			return nil
		}
		if errors.Is(err, redis.Nil) {
			continue
		}
		if err != nil {
			return err
		}
		// A signal stops new work; the job already removed from Redis must finish.
		jobCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), shutdownTimeout)
		s := processJob(jobCtx, j, f, worker, log)
		err = q.SetStatus(jobCtx, s)
		cancel()
		if err != nil {
			return err
		}
		log.Info("job finished", "id", j.ID, "state", s.State, "worker", worker)
	}
	return nil
}

func processJob(ctx context.Context, j job.Job, f objectFiles, worker string, log *slog.Logger) job.Status {
	s := job.Status{ID: j.ID, State: job.Failed, Worker: worker}
	original, err := f.Open(ctx, j.ID, store.Original)
	if err != nil {
		log.Error("fetch original", "id", j.ID, "error", err)
		s.Error = "storage unavailable"
		return s
	}
	data, w, h, err := scale.Thumbnail(io.LimitReader(original, maxBytes+1))
	closeErr := original.Close()
	if err != nil {
		log.Error("scale original", "id", j.ID, "error", err)
		s.Error = "not an image"
		return s
	}
	if closeErr != nil {
		log.Error("read original", "id", j.ID, "error", closeErr)
		s.Error = "storage unavailable"
		return s
	}
	if err := f.Put(ctx, j.ID, store.Thumb, bytes.NewReader(data)); err != nil {
		log.Error("store thumbnail", "id", j.ID, "error", err)
		s.Error = "storage unavailable"
		return s
	}
	s.State, s.Width, s.Height = job.Done, w, h
	return s
}

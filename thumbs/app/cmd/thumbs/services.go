package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"time"

	"github.com/fredimachado/kedgr-examples/thumbs/app/internal/job"
	"github.com/fredimachado/kedgr-examples/thumbs/app/internal/store"
	"github.com/redis/go-redis/v9"
)

type queue interface {
	SetStatus(context.Context, job.Status) error
	Status(context.Context, string) (job.Status, error)
	Push(context.Context, job.Job) error
	Pop(context.Context) (job.Job, error)
	Ping(context.Context) error
}

type redisQueue struct{ client *redis.Client }

func (q redisQueue) SetStatus(ctx context.Context, s job.Status) error {
	b, err := json.Marshal(s)
	if err != nil {
		return err
	}
	return q.client.Set(ctx, job.StatusKey(s.ID), b, 0).Err()
}
func (q redisQueue) Status(ctx context.Context, id string) (job.Status, error) {
	b, err := q.client.Get(ctx, job.StatusKey(id)).Bytes()
	if errors.Is(err, redis.Nil) {
		return job.Status{}, fs.ErrNotExist
	}
	if err != nil {
		return job.Status{}, err
	}
	var s job.Status
	err = json.Unmarshal(b, &s)
	return s, err
}
func (q redisQueue) Push(ctx context.Context, j job.Job) error {
	b, err := json.Marshal(j)
	if err != nil {
		return err
	}
	return q.client.LPush(ctx, job.QueueKey, b).Err()
}
func (q redisQueue) Pop(ctx context.Context) (job.Job, error) {
	values, err := q.client.BRPop(ctx, time.Second, job.QueueKey).Result()
	if err != nil {
		return job.Job{}, err
	}
	var j job.Job
	if err := json.Unmarshal([]byte(values[1]), &j); err != nil {
		return j, err
	}
	if !job.ValidID(j.ID) {
		return j, errors.New("invalid queued job ID")
	}
	return j, nil
}
func (q redisQueue) Ping(ctx context.Context) error { return q.client.Ping(ctx).Err() }

type objectFiles interface {
	Put(context.Context, string, store.Kind, io.Reader) error
	Open(context.Context, string, store.Kind) (io.ReadCloser, error)
	Ping(context.Context) error
}

type httpFiles struct {
	baseURL string
	client  *http.Client
}

func (f httpFiles) request(ctx context.Context, method, path string, body io.Reader) (*http.Response, error) {
	req, err := http.NewRequestWithContext(ctx, method, f.baseURL+path, body)
	if err != nil {
		return nil, err
	}
	res, err := f.client.Do(req)
	if err != nil {
		return nil, err
	}
	if res.StatusCode < 200 || res.StatusCode >= 300 {
		res.Body.Close()
		if res.StatusCode == 404 {
			return nil, fs.ErrNotExist
		}
		return nil, fmt.Errorf("files returned HTTP %d", res.StatusCode)
	}
	return res, nil
}
func (f httpFiles) Put(ctx context.Context, id string, k store.Kind, r io.Reader) error {
	res, err := f.request(ctx, "PUT", "/objects/"+id+"/"+string(k), r)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	_, err = io.Copy(io.Discard, io.LimitReader(res.Body, 1<<16))
	return err
}
func (f httpFiles) Open(ctx context.Context, id string, k store.Kind) (io.ReadCloser, error) {
	res, err := f.request(ctx, "GET", "/objects/"+id+"/"+string(k), nil)
	if err != nil {
		return nil, err
	}
	return res.Body, nil
}
func (f httpFiles) Ping(ctx context.Context) error {
	res, err := f.request(ctx, "GET", "/health", nil)
	if err != nil {
		return err
	}
	return res.Body.Close()
}

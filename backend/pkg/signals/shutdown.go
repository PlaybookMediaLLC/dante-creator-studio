// Copyright 2018 Stefan Prodan (podinfo foundation).
// Copyright 2026 Playbook Interactive Media LLC (Dante for Creators).
// SPDX-License-Identifier: Apache-2.0

package signals

import (
	"context"
	"net/http"
	"sync/atomic"
	"time"

	"go.uber.org/zap"
)

// Drainable represents a stateful component (such as the Remote Director WebSocket Hub)
// that must cleanly drain active connections on SIGTERM.
type Drainable interface {
	Shutdown(ctx context.Context) error
}

// Shutdown orchestrates graceful pod termination inherited from podinfo:
// flips readiness to false, drains WebSocket hubs, cancels background workers,
// and drains in-flight HTTP requests before exiting.
type Shutdown struct {
	logger                *zap.Logger
	serverShutdownTimeout time.Duration
	readinessDelay        time.Duration
}

func NewShutdown(serverShutdownTimeout time.Duration, logger *zap.Logger) *Shutdown {
	return NewShutdownWithReadinessDelay(serverShutdownTimeout, 0, logger)
}

func NewShutdownWithReadinessDelay(serverShutdownTimeout, readinessDelay time.Duration, logger *zap.Logger) *Shutdown {
	if logger == nil {
		logger = zap.NewNop()
	}
	if serverShutdownTimeout <= 0 {
		serverShutdownTimeout = 20 * time.Second
	}
	if readinessDelay < 0 {
		readinessDelay = 0
	}
	return &Shutdown{
		logger:                logger,
		serverShutdownTimeout: serverShutdownTimeout,
		readinessDelay:        readinessDelay,
	}
}

func (s *Shutdown) Graceful(
	stopCh <-chan struct{},
	httpServer *http.Server,
	healthy *int32,
	ready *int32,
	drainables ...Drainable,
) {
	<-stopCh

	// Flip /readyz to 503 FIRST so Kubernetes EndpointSlices/kube-proxy stop routing
	// new traffic to this pod before listeners begin closing.
	if ready != nil {
		atomic.StoreInt32(ready, 0)
	}
	if s.readinessDelay > 0 {
		s.logger.Info("Marked pod not ready; waiting for endpoint propagation before closing listeners",
			zap.Duration("readiness_delay", s.readinessDelay))
		time.Sleep(s.readinessDelay)
	}
	if healthy != nil {
		atomic.StoreInt32(healthy, 0)
	}

	ctx, cancel := context.WithTimeout(context.Background(), s.serverShutdownTimeout)
	defer cancel()

	s.logger.Info("Shutting down dante-api HTTP server & WebSocket hubs", zap.Duration("timeout", s.serverShutdownTimeout))

	for _, d := range drainables {
		if d == nil {
			continue
		}
		if err := d.Shutdown(ctx); err != nil {
			s.logger.Warn("Drainable component shutdown error", zap.Error(err))
		}
	}

	if httpServer != nil {
		if err := httpServer.Shutdown(ctx); err != nil {
			s.logger.Warn("HTTP server graceful shutdown error", zap.Error(err))
		}
	}
}

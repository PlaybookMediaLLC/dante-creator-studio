// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package signals

import (
	"context"
	"sync/atomic"
	"testing"
	"time"

	"go.uber.org/zap"
)

type spyDrainable struct {
	calledAt atomic.Int64
}

func (s *spyDrainable) Shutdown(context.Context) error {
	s.calledAt.Store(time.Now().UnixNano())
	return nil
}

func TestShutdownReadinessDelayOrder(t *testing.T) {
	t.Parallel()

	var healthy int32 = 1
	var ready int32 = 1
	stopCh := make(chan struct{})
	drain := &spyDrainable{}
	const delay = 60 * time.Millisecond

	sd := NewShutdownWithReadinessDelay(2*time.Second, delay, zap.NewNop())

	done := make(chan struct{})
	start := time.Now()
	go func() {
		defer close(done)
		sd.Graceful(stopCh, nil, &healthy, &ready, drain)
	}()

	close(stopCh)

	// Poll briefly to verify ready flips to 0 immediately while healthy remains 1 during delay.
	deadline := time.Now().Add(delay / 2)
	sawReadyZero := false
	for time.Now().Before(deadline) {
		if atomic.LoadInt32(&ready) == 0 {
			sawReadyZero = true
			if atomic.LoadInt32(&healthy) != 1 {
				t.Fatalf("expected healthy=1 during readiness delay, got %d", atomic.LoadInt32(&healthy))
			}
			if drain.calledAt.Load() != 0 {
				t.Fatal("expected drainable Shutdown to wait until readiness delay elapses")
			}
			break
		}
		time.Sleep(2 * time.Millisecond)
	}
	if !sawReadyZero {
		t.Fatal("expected ready to flip to 0 before readiness delay elapsed")
	}

	<-done
	elapsed := time.Since(start)
	if elapsed < delay {
		t.Fatalf("expected graceful shutdown to wait at least %v, elapsed=%v", delay, elapsed)
	}
	if atomic.LoadInt32(&healthy) != 0 || atomic.LoadInt32(&ready) != 0 {
		t.Fatalf("expected healthy=0 and ready=0 after shutdown, got healthy=%d ready=%d",
			atomic.LoadInt32(&healthy), atomic.LoadInt32(&ready))
	}
	if drain.calledAt.Load() == 0 {
		t.Fatal("expected drainable Shutdown to be invoked after readiness delay")
	}
}

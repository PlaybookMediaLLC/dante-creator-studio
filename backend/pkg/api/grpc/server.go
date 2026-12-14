// Copyright 2018 Stefan Prodan (podinfo SRE foundation).
// Copyright 2026 Playbook Interactive Media LLC (Dante for Creators).
// SPDX-License-Identifier: Apache-2.0

package grpc

import (
	"context"
	"errors"
	"fmt"
	"net"
	"strings"
	"sync"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"go.uber.org/zap"
	"google.golang.org/grpc"
	"google.golang.org/grpc/health"
	healthpb "google.golang.org/grpc/health/grpc_health_v1"
	"google.golang.org/grpc/keepalive"
	"google.golang.org/grpc/reflection"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/aiproxy"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/auth"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/org"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/reviews"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/signals"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/version"
)

const (
	defaultGRPCPort       = "9999"
	defaultMaxRecvMsgSize = 4 * 1024 * 1024 // 4 MiB
)

// Compile-time check that Server implements signals.Drainable.
var _ signals.Drainable = (*Server)(nil)

// Config configures the Dante Cloud gRPC server and its domain dependencies.
type Config struct {
	Host            string
	Port            string
	PodID           string
	Verifier        auth.TokenVerifier
	OrgService      *org.Service
	QuotaStore      aiproxy.QuotaStore
	ReviewStore     reviews.Store
	EntMiddlewares  []string
	MetricsRegistry prometheus.Registerer
	MaxRecvMsgSize  int
}

// Server wraps a hardened google.golang.org/grpc.Server with podinfo SRE
// health, reflection, Prometheus RED metrics, panic recovery, request-ID
// correlation, Better Auth JWT verification, and graceful drain on shutdown.
type Server struct {
	config       Config
	grpcServer   *grpc.Server
	healthServer *health.Server
	logger       *zap.Logger

	mu        sync.RWMutex
	listener  net.Listener
	serveDone chan struct{}
}

// NewServer constructs a configured gRPC Server ready to listen via ListenAndServe or Serve.
func NewServer(cfg Config, logger *zap.Logger) *Server {
	if logger == nil {
		logger = zap.NewNop()
	}
	if cfg.MaxRecvMsgSize <= 0 {
		cfg.MaxRecvMsgSize = defaultMaxRecvMsgSize
	}

	metrics := newGRPCMetrics(cfg.MetricsRegistry)

	opts := []grpc.ServerOption{
		grpc.MaxRecvMsgSize(cfg.MaxRecvMsgSize),
		grpc.MaxSendMsgSize(cfg.MaxRecvMsgSize),
		grpc.MaxConcurrentStreams(256),
		grpc.KeepaliveParams(keepalive.ServerParameters{
			MaxConnectionIdle: 5 * time.Minute,
			MaxConnectionAge:  30 * time.Minute,
			Time:              2 * time.Minute,
			Timeout:           20 * time.Second,
		}),
		grpc.ChainUnaryInterceptor(
			unaryMetricsInterceptor(metrics),
			unaryLoggingInterceptor(logger),
			unaryPanicRecoveryInterceptor(logger, metrics),
			unaryAuthInterceptor(cfg.Verifier),
		),
		grpc.ChainStreamInterceptor(
			streamMetricsInterceptor(metrics),
			streamLoggingInterceptor(logger),
			streamPanicRecoveryInterceptor(logger, metrics),
			streamAuthInterceptor(cfg.Verifier),
		),
	}

	grpcServer := grpc.NewServer(opts...)
	healthServer := health.NewServer()
	studioSvc := newStudioService(cfg)

	healthpb.RegisterHealthServer(grpcServer, healthServer)
	reflection.Register(grpcServer)
	RegisterStudioServiceServer(grpcServer, studioSvc)

	s := &Server{
		config:       cfg,
		grpcServer:   grpcServer,
		healthServer: healthServer,
		logger:       logger,
	}
	s.SetServing(true)
	return s
}

// GRPCServer returns the underlying *grpc.Server instance.
func (s *Server) GRPCServer() *grpc.Server {
	return s.grpcServer
}

// Addr returns the bound listener address once ListenAndServe or Serve has started,
// or the configured host:port address before binding.
func (s *Server) Addr() string {
	s.mu.RLock()
	lis := s.listener
	s.mu.RUnlock()
	if lis != nil {
		return lis.Addr().String()
	}
	port := strings.TrimSpace(s.config.Port)
	if port == "" {
		port = defaultGRPCPort
	}
	return net.JoinHostPort(strings.TrimSpace(s.config.Host), port)
}

// SetServing updates the gRPC health status for both overall readiness ("")
// and dante.studio.v1.StudioService.
func (s *Server) SetServing(serving bool) {
	st := healthpb.HealthCheckResponse_NOT_SERVING
	if serving {
		st = healthpb.HealthCheckResponse_SERVING
	}
	s.healthServer.SetServingStatus("", st)
	s.healthServer.SetServingStatus(StudioServiceName, st)
}

// Serve accepts incoming connections on lis until Shutdown or Stop is called.
func (s *Server) Serve(lis net.Listener) error {
	done := make(chan struct{})
	s.mu.Lock()
	s.listener = lis
	s.serveDone = done
	s.mu.Unlock()
	defer close(done)

	err := s.grpcServer.Serve(lis)
	if err != nil && !errors.Is(err, grpc.ErrServerStopped) {
		return err
	}
	return nil
}

// ListenAndServe binds the configured TCP address and serves gRPC requests in a
// background goroutine. Call Addr() after it returns nil to inspect the bound address,
// and call Shutdown(ctx) to drain cleanly.
func (s *Server) ListenAndServe() error {
	port := strings.TrimSpace(s.config.Port)
	if port == "" {
		port = defaultGRPCPort
	}
	addr := net.JoinHostPort(strings.TrimSpace(s.config.Host), port)
	lis, err := net.Listen("tcp", addr)
	if err != nil {
		return fmt.Errorf("listen grpc on %s: %w", addr, err)
	}

	done := make(chan struct{})
	s.mu.Lock()
	s.listener = lis
	s.serveDone = done
	s.mu.Unlock()

	s.logger.Info("Starting dante-api gRPC server",
		zap.String("addr", lis.Addr().String()),
		zap.String("version", version.VERSION),
	)

	go func() {
		defer close(done)
		if err := s.grpcServer.Serve(lis); err != nil && !errors.Is(err, grpc.ErrServerStopped) {
			s.logger.Error("dante-api gRPC server stopped with error", zap.Error(err))
		}
	}()
	return nil
}

// Shutdown implements signals.Drainable by flipping gRPC health to NOT_SERVING,
// invoking GracefulStop, and forcing Stop if ctx expires before active RPCs drain.
func (s *Server) Shutdown(ctx context.Context) error {
	s.SetServing(false)
	s.healthServer.Shutdown()

	stopped := make(chan struct{})
	go func() {
		defer close(stopped)
		s.grpcServer.GracefulStop()
	}()

	var retErr error
	select {
	case <-stopped:
	case <-ctx.Done():
		s.logger.Warn("gRPC graceful drain timed out; forcing immediate stop", zap.Error(ctx.Err()))
		s.grpcServer.Stop()
		<-stopped
		retErr = ctx.Err()
	}

	s.mu.RLock()
	serveDone := s.serveDone
	s.mu.RUnlock()
	if serveDone != nil {
		<-serveDone
	}

	return retErr
}

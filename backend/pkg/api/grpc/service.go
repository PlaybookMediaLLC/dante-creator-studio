// Copyright 2018 Stefan Prodan (podinfo SRE foundation).
// Copyright 2026 Playbook Interactive Media LLC (Dante for Creators).
// SPDX-License-Identifier: Apache-2.0

package grpc

import (
	"context"
	"errors"
	"os"
	"runtime"
	"strings"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/types/known/structpb"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/aiproxy"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/auth"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/org"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/reviews"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/version"
)

// StudioServiceName is the canonical gRPC full service name for Dante Cloud Studio RPCs.
const StudioServiceName = "dante.studio.v1.StudioService"

// VersionResponse is returned by dante.studio.v1.StudioService/Version.
type VersionResponse struct {
	Version        string   `json:"version"`
	Revision       string   `json:"revision"`
	PodID          string   `json:"pod_id"`
	EntMiddlewares []string `json:"ent_middlewares"`
}

// InfoResponse is returned by dante.studio.v1.StudioService/Info with safe runtime metadata only.
type InfoResponse struct {
	Hostname  string `json:"hostname"`
	PodID     string `json:"pod_id"`
	Version   string `json:"version"`
	Revision  string `json:"revision"`
	NumCPU    int    `json:"num_cpu"`
	GoVersion string `json:"go_version"`
}

// CheckOrgPolicyRequest identifies the organization or workspace to inspect.
type CheckOrgPolicyRequest struct {
	OrgID       string `json:"org_id,omitempty"`
	WorkspaceID string `json:"workspace_id,omitempty"`
}

// CheckOrgPolicyResponse reports the authoritative organization security posture.
type CheckOrgPolicyResponse struct {
	OrgID                 string `json:"org_id"`
	PlanTier              string `json:"plan_tier"`
	EnforceLocalOnlyMedia bool   `json:"enforce_local_only_media"`
	AllowHostedAI         bool   `json:"allow_hosted_ai"`
	SSOEnforced           bool   `json:"sso_enforced"`
	RequireMFA            bool   `json:"require_mfa"`
}

// GetQuotaStatusRequest identifies the organization whose AI quota limits and usage to query.
type GetQuotaStatusRequest struct {
	OrgID string `json:"org_id,omitempty"`
}

// GetQuotaStatusResponse reports live AI proxy quota limits and current-period usage.
type GetQuotaStatusResponse struct {
	OrgID             string `json:"org_id"`
	PlanTier          string `json:"plan_tier"`
	AllowHostedAI     bool   `json:"allow_hosted_ai"`
	BillingPeriod     string `json:"billing_period"`
	GenerateLimit     int    `json:"generate_limit"`
	ImageLimit        int    `json:"image_limit"`
	GenerateUsed      int    `json:"generate_used"`
	ImageUsed         int    `json:"image_used"`
	GenerateRemaining int    `json:"generate_remaining"`
	ImageRemaining    int    `json:"image_remaining"`
}

// VerifyApprovalLockRequest carries a raw client review capability token for verification.
type VerifyApprovalLockRequest struct {
	Token string `json:"token"`
}

// VerifyApprovalLockResponse reports the cryptographic revision-lock state of a review token.
type VerifyApprovalLockResponse struct {
	Locked        bool   `json:"locked"`
	LockStatus    string `json:"lock_status"`
	ScriptSHA256  string `json:"script_sha256"`
	ApprovedBy    string `json:"approved_by"`
	Expired       bool   `json:"expired"`
	Revoked       bool   `json:"revoked"`
	CertificateID string `json:"certificate_id,omitempty"`
}

// StudioServiceServer defines the protobuf-backed gRPC handler interface for dante.studio.v1.StudioService.
type StudioServiceServer interface {
	Version(ctx context.Context, req *structpb.Struct) (*structpb.Struct, error)
	Info(ctx context.Context, req *structpb.Struct) (*structpb.Struct, error)
	CheckOrgPolicy(ctx context.Context, req *structpb.Struct) (*structpb.Struct, error)
	GetQuotaStatus(ctx context.Context, req *structpb.Struct) (*structpb.Struct, error)
	VerifyApprovalLock(ctx context.Context, req *structpb.Struct) (*structpb.Struct, error)
}

// RegisterStudioServiceServer registers srv on s under dante.studio.v1.StudioService.
func RegisterStudioServiceServer(s grpc.ServiceRegistrar, srv StudioServiceServer) {
	s.RegisterService(&StudioServiceDesc, srv)
}

// StudioServiceDesc is the gRPC service descriptor for dante.studio.v1.StudioService.
var StudioServiceDesc = grpc.ServiceDesc{
	ServiceName: StudioServiceName,
	HandlerType: (*StudioServiceServer)(nil),
	Methods: []grpc.MethodDesc{
		{MethodName: "Version", Handler: studioVersionHandler},
		{MethodName: "Info", Handler: studioInfoHandler},
		{MethodName: "CheckOrgPolicy", Handler: studioCheckOrgPolicyHandler},
		{MethodName: "GetQuotaStatus", Handler: studioGetQuotaStatusHandler},
		{MethodName: "VerifyApprovalLock", Handler: studioVerifyApprovalLockHandler},
	},
	Streams:  []grpc.StreamDesc{},
	Metadata: "dante/studio/v1/studio.proto",
}

func handleStudioUnary(
	srv any,
	ctx context.Context,
	dec func(any) error,
	interceptor grpc.UnaryServerInterceptor,
	fullMethod string,
	call func(StudioServiceServer, context.Context, *structpb.Struct) (*structpb.Struct, error),
) (any, error) {
	in := new(structpb.Struct)
	if err := dec(in); err != nil {
		return nil, err
	}
	server, ok := srv.(StudioServiceServer)
	if !ok {
		return nil, status.Error(codes.Internal, "invalid studio service handler")
	}
	if interceptor == nil {
		return call(server, ctx, in)
	}
	info := &grpc.UnaryServerInfo{
		Server:     srv,
		FullMethod: fullMethod,
	}
	handler := func(ctx context.Context, req any) (any, error) {
		msg, ok := req.(*structpb.Struct)
		if !ok {
			return nil, status.Error(codes.InvalidArgument, "invalid request payload")
		}
		return call(server, ctx, msg)
	}
	return interceptor(ctx, in, info, handler)
}

func studioVersionHandler(srv any, ctx context.Context, dec func(any) error, interceptor grpc.UnaryServerInterceptor) (any, error) {
	return handleStudioUnary(srv, ctx, dec, interceptor, "/"+StudioServiceName+"/Version", StudioServiceServer.Version)
}

func studioInfoHandler(srv any, ctx context.Context, dec func(any) error, interceptor grpc.UnaryServerInterceptor) (any, error) {
	return handleStudioUnary(srv, ctx, dec, interceptor, "/"+StudioServiceName+"/Info", StudioServiceServer.Info)
}

func studioCheckOrgPolicyHandler(srv any, ctx context.Context, dec func(any) error, interceptor grpc.UnaryServerInterceptor) (any, error) {
	return handleStudioUnary(srv, ctx, dec, interceptor, "/"+StudioServiceName+"/CheckOrgPolicy", StudioServiceServer.CheckOrgPolicy)
}

func studioGetQuotaStatusHandler(srv any, ctx context.Context, dec func(any) error, interceptor grpc.UnaryServerInterceptor) (any, error) {
	return handleStudioUnary(srv, ctx, dec, interceptor, "/"+StudioServiceName+"/GetQuotaStatus", StudioServiceServer.GetQuotaStatus)
}

func studioVerifyApprovalLockHandler(srv any, ctx context.Context, dec func(any) error, interceptor grpc.UnaryServerInterceptor) (any, error) {
	return handleStudioUnary(srv, ctx, dec, interceptor, "/"+StudioServiceName+"/VerifyApprovalLock", StudioServiceServer.VerifyApprovalLock)
}

type studioService struct {
	podID          string
	entMiddlewares []string
	orgService     *org.Service
	quotaStore     aiproxy.QuotaStore
	reviewStore    reviews.Store
	now            func() time.Time
}

func newStudioService(cfg Config) *studioService {
	podID := strings.TrimSpace(cfg.PodID)
	if podID == "" {
		if hn, err := os.Hostname(); err == nil && hn != "" {
			podID = hn
		} else {
			podID = "dante-grpc"
		}
	}
	mws := make([]string, len(cfg.EntMiddlewares))
	copy(mws, cfg.EntMiddlewares)
	return &studioService{
		podID:          podID,
		entMiddlewares: mws,
		orgService:     cfg.OrgService,
		quotaStore:     cfg.QuotaStore,
		reviewStore:    cfg.ReviewStore,
		now:            func() time.Time { return time.Now().UTC() },
	}
}

func (s *studioService) Version(_ context.Context, _ *structpb.Struct) (*structpb.Struct, error) {
	resp := VersionResponse{
		Version:        version.VERSION,
		Revision:       version.REVISION,
		PodID:          s.podID,
		EntMiddlewares: append([]string{}, s.entMiddlewares...),
	}
	st, err := EncodeStruct(resp)
	if err != nil {
		return nil, status.Error(codes.Internal, "failed to encode version response")
	}
	return st, nil
}

func (s *studioService) Info(_ context.Context, _ *structpb.Struct) (*structpb.Struct, error) {
	hostname, _ := os.Hostname()
	resp := InfoResponse{
		Hostname:  hostname,
		PodID:     s.podID,
		Version:   version.VERSION,
		Revision:  version.REVISION,
		NumCPU:    runtime.NumCPU(),
		GoVersion: runtime.Version(),
	}
	st, err := EncodeStruct(resp)
	if err != nil {
		return nil, status.Error(codes.Internal, "failed to encode info response")
	}
	return st, nil
}

func (s *studioService) CheckOrgPolicy(ctx context.Context, reqStruct *structpb.Struct) (*structpb.Struct, error) {
	principal, ok := auth.PrincipalFromContext(ctx)
	if !ok {
		return nil, status.Error(codes.Unauthenticated, "authentication required")
	}

	var req CheckOrgPolicyRequest
	if err := DecodeStruct(reqStruct, &req); err != nil {
		return nil, status.Error(codes.InvalidArgument, "invalid check_org_policy request")
	}

	reqOrgID := strings.TrimSpace(req.OrgID)
	orgID := reqOrgID
	if orgID == "" {
		orgID = strings.TrimSpace(principal.OrgID)
	}
	if principal.IsAPIKey {
		keyOrgID := strings.TrimSpace(principal.OrgID)
		if keyOrgID == "" {
			return nil, status.Error(codes.PermissionDenied, "api key must be scoped to an organization")
		}
		if orgID != "" && orgID != keyOrgID {
			return nil, status.Error(codes.PermissionDenied, "access denied to organization")
		}
	}
	workspaceID := strings.TrimSpace(req.WorkspaceID)
	if workspaceID == "" && (reqOrgID == "" || reqOrgID == strings.TrimSpace(principal.OrgID)) {
		workspaceID = strings.TrimSpace(principal.WorkspaceID)
	}

	resp, err := s.resolveOrgPolicy(ctx, principal, orgID, workspaceID)
	if err != nil {
		return nil, err
	}

	st, err := EncodeStruct(resp)
	if err != nil {
		return nil, status.Error(codes.Internal, "failed to encode org policy response")
	}
	return st, nil
}

func (s *studioService) resolveOrgPolicy(
	ctx context.Context,
	principal auth.Principal,
	orgID string,
	workspaceID string,
) (CheckOrgPolicyResponse, error) {
	if principal.IsAPIKey {
		keyOrgID := strings.TrimSpace(principal.OrgID)
		if keyOrgID == "" {
			return CheckOrgPolicyResponse{}, status.Error(codes.PermissionDenied, "api key must be scoped to an organization")
		}
		if orgID != "" && orgID != keyOrgID {
			return CheckOrgPolicyResponse{}, status.Error(codes.PermissionDenied, "access denied to organization")
		}
	}
	if s.orgService == nil {
		if orgID != "" && orgID != strings.TrimSpace(principal.OrgID) {
			return CheckOrgPolicyResponse{}, status.Error(codes.PermissionDenied, "access denied to organization")
		}
		if workspaceID != "" && workspaceID != strings.TrimSpace(principal.WorkspaceID) && workspaceID != orgID {
			return CheckOrgPolicyResponse{}, status.Error(codes.PermissionDenied, "access denied to workspace")
		}
		if orgID == "" {
			return CheckOrgPolicyResponse{}, status.Error(codes.InvalidArgument, "org_id is required")
		}
		planTier := strings.TrimSpace(principal.PlanTier)
		if planTier == "" {
			planTier = string(aiproxy.TierFree)
		}
		return CheckOrgPolicyResponse{
			OrgID:                 orgID,
			PlanTier:              string(aiproxy.NormalizePlanTier(aiproxy.PlanTier(planTier))),
			EnforceLocalOnlyMedia: principal.EnforceLocalOnlyNDA,
			AllowHostedAI:         principal.AllowHostedAI,
			SSOEnforced:           false,
			RequireMFA:            false,
		}, nil
	}

	memberships, err := s.orgService.ListOrgs(ctx, principal)
	if err != nil {
		return CheckOrgPolicyResponse{}, mapOrgError(err)
	}

	var matched *org.OrgMembership
	for i := range memberships {
		m := &memberships[i]
		if orgID != "" && m.Organization.ID == orgID {
			matched = m
			break
		}
		if orgID == "" && workspaceID != "" && (m.DefaultWorkspaceID == workspaceID || m.Organization.ID == workspaceID) {
			matched = m
			break
		}
	}
	if matched == nil && orgID == "" && workspaceID == "" && len(memberships) == 1 {
		matched = &memberships[0]
	}

	if matched == nil {
		if orgID == "" && workspaceID == "" {
			return CheckOrgPolicyResponse{}, status.Error(codes.NotFound, "no organization membership found")
		}
		if orgID != "" {
			if _, secErr := s.orgService.GetSecurityPolicy(ctx, principal, orgID); secErr != nil {
				return CheckOrgPolicyResponse{}, mapOrgError(secErr)
			}
		}
		return CheckOrgPolicyResponse{}, status.Error(codes.PermissionDenied, "access denied to organization")
	}

	if principal.IsAPIKey && matched.Organization.ID != strings.TrimSpace(principal.OrgID) {
		return CheckOrgPolicyResponse{}, status.Error(codes.PermissionDenied, "access denied to organization")
	}

	// Enforce target organization MFA and SSO security posture regardless of JWT active org.
	if matched.Organization.RequireMFA && !principal.MFAVerified {
		return CheckOrgPolicyResponse{}, status.Error(codes.PermissionDenied, "mfa_required")
	}
	if matched.Organization.SSOEnforced && principal.AuthMethod != "sso" {
		return CheckOrgPolicyResponse{}, status.Error(codes.PermissionDenied, "sso_required")
	}

	// Never query IsLocalOnlyNDAEnabledForWorkspace with an unverified caller-supplied
	// workspace_id; verify it belongs to matched.Organization.ID first.
	if workspaceID != "" && !workspaceBelongsToMembership(matched, workspaceID) {
		return CheckOrgPolicyResponse{}, status.Error(codes.PermissionDenied, "workspace does not belong to organization")
	}

	// Double-check live workspace NDA posture via authoritative workspace resolver; fail closed on error.
	lookupID := workspaceID
	if lookupID == "" {
		lookupID = matched.DefaultWorkspaceID
	}
	if lookupID == "" {
		lookupID = matched.Organization.ID
	}
	enforceLocalOnly, ndaErr := s.orgService.IsLocalOnlyNDAEnabledForWorkspace(ctx, lookupID)
	if ndaErr != nil {
		return CheckOrgPolicyResponse{}, status.Error(codes.Unavailable, "failed to verify workspace NDA policy")
	}

	return CheckOrgPolicyResponse{
		OrgID:                 matched.Organization.ID,
		PlanTier:              matched.Organization.PlanTier,
		EnforceLocalOnlyMedia: enforceLocalOnly,
		AllowHostedAI:         matched.Organization.AllowHostedAI,
		SSOEnforced:           matched.Organization.SSOEnforced,
		RequireMFA:            matched.Organization.RequireMFA,
	}, nil
}

func (s *studioService) GetQuotaStatus(ctx context.Context, reqStruct *structpb.Struct) (*structpb.Struct, error) {
	principal, ok := auth.PrincipalFromContext(ctx)
	if !ok {
		return nil, status.Error(codes.Unauthenticated, "authentication required")
	}

	var req GetQuotaStatusRequest
	if err := DecodeStruct(reqStruct, &req); err != nil {
		return nil, status.Error(codes.InvalidArgument, "invalid get_quota_status request")
	}

	reqOrgID := strings.TrimSpace(req.OrgID)
	orgID := reqOrgID
	if orgID == "" {
		orgID = strings.TrimSpace(principal.OrgID)
	}
	if principal.IsAPIKey {
		keyOrgID := strings.TrimSpace(principal.OrgID)
		if keyOrgID == "" {
			return nil, status.Error(codes.PermissionDenied, "api key must be scoped to an organization")
		}
		if orgID != "" && orgID != keyOrgID {
			return nil, status.Error(codes.PermissionDenied, "access denied to organization")
		}
	}

	planTier := strings.TrimSpace(principal.PlanTier)
	allowHostedAI := principal.AllowHostedAI

	requestedDifferentOrg := reqOrgID != "" && reqOrgID != strings.TrimSpace(principal.OrgID)
	if s.orgService != nil {
		wsLookup := ""
		if orgID == "" {
			wsLookup = strings.TrimSpace(principal.WorkspaceID)
		}
		policy, err := s.resolveOrgPolicy(ctx, principal, orgID, wsLookup)
		if err != nil {
			return nil, err
		}
		orgID = policy.OrgID
		planTier = policy.PlanTier
		allowHostedAI = policy.AllowHostedAI
	} else if requestedDifferentOrg {
		return nil, status.Error(codes.PermissionDenied, "access denied to organization")
	}

	if orgID == "" {
		return nil, status.Error(codes.InvalidArgument, "org_id is required")
	}

	normTier := aiproxy.NormalizePlanTier(aiproxy.PlanTier(planTier))
	genLimit := aiproxy.TierMonthlyLimit(normTier, aiproxy.KindGenerate)
	imgLimit := aiproxy.TierMonthlyLimit(normTier, aiproxy.KindImage)
	period := aiproxy.CurrentBillingPeriod(s.now())

	var genUsed, imgUsed int
	if s.quotaStore != nil {
		var err error
		genUsed, err = s.quotaStore.SumActiveUnits(ctx, orgID, period, aiproxy.KindGenerate)
		if err != nil {
			return nil, status.Error(codes.Internal, "failed to query generate quota usage")
		}
		imgUsed, err = s.quotaStore.SumActiveUnits(ctx, orgID, period, aiproxy.KindImage)
		if err != nil {
			return nil, status.Error(codes.Internal, "failed to query image quota usage")
		}
	}

	resp := GetQuotaStatusResponse{
		OrgID:             orgID,
		PlanTier:          string(normTier),
		AllowHostedAI:     allowHostedAI,
		BillingPeriod:     period,
		GenerateLimit:     genLimit,
		ImageLimit:        imgLimit,
		GenerateUsed:      genUsed,
		ImageUsed:         imgUsed,
		GenerateRemaining: max(0, genLimit-genUsed),
		ImageRemaining:    max(0, imgLimit-imgUsed),
	}

	st, err := EncodeStruct(resp)
	if err != nil {
		return nil, status.Error(codes.Internal, "failed to encode quota status response")
	}
	return st, nil
}

func (s *studioService) VerifyApprovalLock(ctx context.Context, reqStruct *structpb.Struct) (*structpb.Struct, error) {
	var req VerifyApprovalLockRequest
	if err := DecodeStruct(reqStruct, &req); err != nil {
		return nil, status.Error(codes.InvalidArgument, "invalid verify_approval_lock request")
	}

	token := strings.TrimSpace(req.Token)
	if token == "" {
		return nil, status.Error(codes.InvalidArgument, "token is required")
	}
	if s.reviewStore == nil {
		return nil, status.Error(codes.Unavailable, "review store not configured")
	}

	// Never log or echo the raw capability token; lookup exclusively by SHA-256 digest.
	tokenHash := reviews.HashToken(token)
	rev, err := s.reviewStore.GetByTokenHash(ctx, tokenHash)
	if err != nil {
		if errors.Is(err, reviews.ErrNotFound) {
			return nil, status.Error(codes.NotFound, "review not found")
		}
		return nil, status.Error(codes.Internal, "failed to verify approval lock")
	}

	now := s.now()
	revoked := rev.RevokedAt != nil
	expired := !rev.ExpiresAt.IsZero() && !now.Before(rev.ExpiresAt.UTC())

	if revoked || expired {
		statusLabel := "expired"
		if revoked {
			statusLabel = "revoked"
		}
		resp := VerifyApprovalLockResponse{
			Locked:        false,
			LockStatus:    statusLabel,
			ScriptSHA256:  "",
			ApprovedBy:    "",
			Expired:       expired,
			Revoked:       revoked,
			CertificateID: "",
		}
		st, err := EncodeStruct(resp)
		if err != nil {
			return nil, status.Error(codes.Internal, "failed to encode approval lock response")
		}
		return st, nil
	}

	lockStatus := reviews.VerifyRevisionLock(rev)

	scriptSHA256 := rev.LockedRevisionHash
	if scriptSHA256 == "" {
		if computed, hashErr := reviews.ComputeRevisionHash(rev.CurrentRevision); hashErr == nil {
			scriptSHA256 = computed
		} else {
			scriptSHA256 = rev.ExpectedRevisionHash
		}
	}

	resp := VerifyApprovalLockResponse{
		Locked:        rev.Locked && lockStatus == reviews.LockStatusLockedValid,
		LockStatus:    string(lockStatus),
		ScriptSHA256:  scriptSHA256,
		ApprovedBy:    rev.LockedBy,
		Expired:       false,
		Revoked:       false,
		CertificateID: rev.CertificateID,
	}

	st, err := EncodeStruct(resp)
	if err != nil {
		return nil, status.Error(codes.Internal, "failed to encode approval lock response")
	}
	return st, nil
}

func workspaceBelongsToMembership(m *org.OrgMembership, workspaceID string) bool {
	if m == nil || workspaceID == "" {
		return false
	}
	if m.DefaultWorkspaceID != "" && workspaceID == m.DefaultWorkspaceID {
		return true
	}
	return workspaceID == m.Organization.ID
}

func mapOrgError(err error) error {
	switch {
	case errors.Is(err, org.ErrMFARequired):
		return status.Error(codes.PermissionDenied, "mfa_required")
	case errors.Is(err, org.ErrSSORequired):
		return status.Error(codes.PermissionDenied, "sso_required")
	case errors.Is(err, org.ErrForbidden):
		return status.Error(codes.PermissionDenied, "access denied to organization")
	case errors.Is(err, org.ErrNotFound):
		return status.Error(codes.NotFound, "organization not found")
	case errors.Is(err, org.ErrInvalidInput):
		return status.Error(codes.InvalidArgument, "invalid organization request")
	default:
		return status.Error(codes.Internal, "failed to resolve organization policy")
	}
}

// StudioClient provides typed Go wrapper methods over a standard *grpc.ClientConn
// for calling dante.studio.v1.StudioService RPCs.
type StudioClient struct {
	cc grpc.ClientConnInterface
}

// NewStudioClient wraps cc in a typed dante.studio.v1.StudioService client.
func NewStudioClient(cc grpc.ClientConnInterface) *StudioClient {
	return &StudioClient{cc: cc}
}

// Version invokes dante.studio.v1.StudioService/Version.
func (c *StudioClient) Version(ctx context.Context, opts ...grpc.CallOption) (VersionResponse, error) {
	var out VersionResponse
	if err := c.invoke(ctx, "/"+StudioServiceName+"/Version", nil, &out, opts...); err != nil {
		return VersionResponse{}, err
	}
	return out, nil
}

// Info invokes dante.studio.v1.StudioService/Info.
func (c *StudioClient) Info(ctx context.Context, opts ...grpc.CallOption) (InfoResponse, error) {
	var out InfoResponse
	if err := c.invoke(ctx, "/"+StudioServiceName+"/Info", nil, &out, opts...); err != nil {
		return InfoResponse{}, err
	}
	return out, nil
}

// CheckOrgPolicy invokes dante.studio.v1.StudioService/CheckOrgPolicy.
func (c *StudioClient) CheckOrgPolicy(ctx context.Context, req CheckOrgPolicyRequest, opts ...grpc.CallOption) (CheckOrgPolicyResponse, error) {
	var out CheckOrgPolicyResponse
	if err := c.invoke(ctx, "/"+StudioServiceName+"/CheckOrgPolicy", req, &out, opts...); err != nil {
		return CheckOrgPolicyResponse{}, err
	}
	return out, nil
}

// GetQuotaStatus invokes dante.studio.v1.StudioService/GetQuotaStatus.
func (c *StudioClient) GetQuotaStatus(ctx context.Context, req GetQuotaStatusRequest, opts ...grpc.CallOption) (GetQuotaStatusResponse, error) {
	var out GetQuotaStatusResponse
	if err := c.invoke(ctx, "/"+StudioServiceName+"/GetQuotaStatus", req, &out, opts...); err != nil {
		return GetQuotaStatusResponse{}, err
	}
	return out, nil
}

// VerifyApprovalLock invokes dante.studio.v1.StudioService/VerifyApprovalLock.
func (c *StudioClient) VerifyApprovalLock(ctx context.Context, req VerifyApprovalLockRequest, opts ...grpc.CallOption) (VerifyApprovalLockResponse, error) {
	var out VerifyApprovalLockResponse
	if err := c.invoke(ctx, "/"+StudioServiceName+"/VerifyApprovalLock", req, &out, opts...); err != nil {
		return VerifyApprovalLockResponse{}, err
	}
	return out, nil
}

func (c *StudioClient) invoke(ctx context.Context, method string, req any, resp any, opts ...grpc.CallOption) error {
	in, err := EncodeStruct(req)
	if err != nil {
		return err
	}
	out := new(structpb.Struct)
	if err := c.cc.Invoke(ctx, method, in, out, opts...); err != nil {
		return err
	}
	return DecodeStruct(out, resp)
}

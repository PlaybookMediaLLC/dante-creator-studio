// Copyright 2018 Stefan Prodan (podinfo SRE foundation).
// Copyright 2026 Playbook Interactive Media LLC (Dante for Creators).
// SPDX-License-Identifier: Apache-2.0

// Package grpc provides the hardened Dante Cloud gRPC server built on the
// podinfo SRE foundation, exposing standard gRPC health, reflection, and
// dante.studio.v1.StudioService RPCs with zero unsafe demo or chaos endpoints.
package grpc

import (
	"encoding/json"
	"fmt"

	"google.golang.org/grpc/encoding"
	"google.golang.org/protobuf/encoding/protojson"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/known/structpb"
)

// JSONCodecName is the gRPC content subtype name for JSON-encoded payloads.
const JSONCodecName = "json"

func init() {
	encoding.RegisterCodec(JSONCodec{})
}

// JSONCodec implements google.golang.org/grpc/encoding.Codec for callers that
// opt into grpc.CallContentSubtype("json"), while default gRPC traffic continues
// using standard protobuf wire encoding via structpb.Struct.
type JSONCodec struct{}

// Name returns the content subtype name ("json").
func (JSONCodec) Name() string {
	return JSONCodecName
}

// Marshal encodes v to JSON, using protojson when v implements proto.Message.
func (JSONCodec) Marshal(v any) ([]byte, error) {
	if msg, ok := v.(proto.Message); ok {
		return protojson.MarshalOptions{UseProtoNames: true, EmitUnpopulated: true}.Marshal(msg)
	}
	return json.Marshal(v)
}

// Unmarshal decodes JSON bytes into v, using protojson when v implements proto.Message.
func (JSONCodec) Unmarshal(data []byte, v any) error {
	if msg, ok := v.(proto.Message); ok {
		return protojson.UnmarshalOptions{DiscardUnknown: true}.Unmarshal(data, msg)
	}
	return json.Unmarshal(data, v)
}

// EncodeStruct converts a JSON-serializable Go value into a standard protobuf
// *structpb.Struct so RPC payloads travel natively over the default protobuf
// wire codec without requiring an external protoc toolchain.
func EncodeStruct(v any) (*structpb.Struct, error) {
	if v == nil {
		return &structpb.Struct{}, nil
	}
	raw, err := json.Marshal(v)
	if err != nil {
		return nil, fmt.Errorf("marshal struct payload: %w", err)
	}
	var m map[string]any
	if err := json.Unmarshal(raw, &m); err != nil {
		return nil, fmt.Errorf("normalize struct payload: %w", err)
	}
	if m == nil {
		m = map[string]any{}
	}
	st, err := structpb.NewStruct(m)
	if err != nil {
		return nil, fmt.Errorf("build structpb.Struct: %w", err)
	}
	return st, nil
}

// DecodeStruct decodes a standard protobuf *structpb.Struct into dst.
func DecodeStruct(st *structpb.Struct, dst any) error {
	if st == nil || dst == nil {
		return nil
	}
	raw, err := st.MarshalJSON()
	if err != nil {
		return fmt.Errorf("marshal structpb.Struct: %w", err)
	}
	if err := json.Unmarshal(raw, dst); err != nil {
		return fmt.Errorf("unmarshal struct payload: %w", err)
	}
	return nil
}

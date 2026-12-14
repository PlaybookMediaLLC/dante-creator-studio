// Copyright 2018 Stefan Prodan (podinfo SRE foundation).
// Copyright 2026 Playbook Interactive Media LLC (Dante for Creators).
// SPDX-License-Identifier: Apache-2.0

package main

import (
	"fmt"

	"github.com/spf13/cobra"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/version"
)

func newVersionCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "version",
		Short: "Print podcli version and build revision",
		Args:  cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			_, err := fmt.Fprintf(cmd.OutOrStdout(), "podcli %s (revision %s)\n", version.VERSION, version.REVISION)
			return err
		},
	}
}

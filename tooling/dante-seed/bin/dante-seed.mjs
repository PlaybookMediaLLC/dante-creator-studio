#!/usr/bin/env node
// SPDX-License-Identifier: Apache-2.0
import { runCli } from '../src/prompts.mjs'

const exitCode = await runCli(process.argv.slice(2))
process.exitCode = exitCode

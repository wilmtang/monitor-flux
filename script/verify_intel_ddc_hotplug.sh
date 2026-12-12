#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
# Affero General Public License v3.0 or later. See LICENSE. No warranty.

set -euo pipefail

root_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
probe_dir="$(mktemp -d "${TMPDIR:-/tmp}/monitorflux-intel-ddc.XXXXXXXX")"
trap 'rm -rf -- "$probe_dir"' EXIT

sources="$root_dir/Sources/MonitorFlux"
xcrun swiftc -swift-version 6 -warnings-as-errors -target "$(uname -m)-apple-macos14.0" \
  -module-cache-path "$probe_dir/modules" -o "$probe_dir/probe" \
  "$root_dir/script/verify_intel_ddc_hotplug.swift" \
  "$sources"/Services/{NativeDDCBackend,DisplayService,CoreDisplayInfo}.swift \
  "$sources/Models/DisplayInfo.swift" \
  "$sources"/Support/{Clamping,ControlRanges,DisplayIdentity,LaunchEnvironment}.swift \
  -framework AppKit -framework CoreGraphics -framework IOKit

"$probe_dir/probe" "$@"

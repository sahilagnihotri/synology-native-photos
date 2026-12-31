#!/usr/bin/env bash
# Checks the libraries of the apps against the public lists of known security
# problems. Run it before every release.
#
#   Rust   cargo audit on Cargo.lock (installs cargo-audit when it is missing)
#   .NET   dotnet list package --vulnerable, only where dotnet is installed:
#          the Windows app on Windows, the Linux app on Linux
#          (scripts/linux/docker.sh scripts/shared/audit-deps.sh)
#
# Not a stage of scripts/ci: a newly published problem would turn the gate red
# for a change that has nothing to do with it. Needs the network.
#
# Usage: scripts/shared/audit-deps.sh
# Exit code: 0 when nothing is known, 1 when a library has a known problem or a
# check could not run. Unmaintained libraries are listed but do not fail it.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$SCRIPT_DIR/common.sh"
set +e
cd "$(repo_root)" || exit 1
load_cargo_env
failed=0

step "== Rust libraries"
have cargo-audit || cargo install cargo-audit --locked
if ! cargo audit; then
  err "Rust: a known problem, or the check did not run"
  failed=1
fi

if have dotnet; then
  step "== .NET libraries"
  # Each app can only be restored on its own system.
  if [ -n "${WINDIR:-}" ]; then
    projects=(platforms/windows/src/*/*.csproj)
  else
    projects=(platforms/linux/src/*/*.csproj)
    warn "The Windows app is only checked on Windows"
  fi
  for project in "${projects[@]}"; do
    [ -f "$(dirname "$project")/obj/project.assets.json" ] || dotnet restore "$project" >/dev/null
    # dotnet answers 0 even when it finds something, so read the report.
    if ! report="$(dotnet list "$project" package --vulnerable --include-transitive --format json)"; then
      err "$project: the check did not run"
      failed=1
    elif printf '%s' "$report" | grep -q '"vulnerabilities"'; then
      printf '%s\n' "$report"
      err "$project: a known problem"
      failed=1
    else
      info "$(basename "$project"): nothing known"
    fi
  done
else
  warn ".NET libraries not checked: dotnet is not installed"
fi

exit "$failed"

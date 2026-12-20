#!/usr/bin/env bash
# The end-to-end test scenario in .NET (e2e/README.md): `scenario` or `crash`, in an ASP.NET Core app with the
# app's OpenTelemetry and the Fita packages, as a customer's app would run. The restore is the one locked by
# packages.lock.json. The app runs as a child, not through exec: .NET ends an unhandled error with SIGABRT, and
# bash returns the code as the terminal would show it (128 + 6 = 134).
set -euo pipefail
cd "$(dirname "$0")/../dotnet"
export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1 DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1
build() {
	dotnet build e2e/Scenario -c Release -p:RestoreLockedMode=true -v quiet -nologo -clp:ErrorsOnly >&2 \
		|| { echo "the scenario app did not build" >&2; exit 70; }
}
case "${1:-}" in
	scenario | crash)
		build
		status=0
		dotnet e2e/Scenario/bin/Release/net10.0/Scenario.dll "$1" || status=$?
		exit "$status"
		;;
	*) echo "usage: e2e/dotnet.sh scenario|crash" >&2; exit 64 ;;
esac

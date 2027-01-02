#!/usr/bin/env bash
# The part of check-app.sh that runs in the container: in-container.sh <Debug|Release>...
# /w/src is a copy of platforms/windows that may be changed, /nuget keeps the packages.
set -euo pipefail
export NUGET_PACKAGES=/nuget EnableWindowsTargeting=true
P=/w/src/platforms/windows
APP=$P/src/MySynologyPhotos.App/MySynologyPhotos.App.csproj
TESTS=$P/tests/MySynologyPhotos.Tests/MySynologyPhotos.Tests.csproj
SOURCE=(--source https://api.nuget.org/v3/index.json)

# Core and the tests as Windows compiles them.
WIN="\$(\[MSBuild\]::IsOSPlatform('Windows'))"
sed -i "s/!$WIN/false/; s/$WIN/true/" "$P/src/MySynologyPhotos.Core/MySynologyPhotos.Core.csproj" "$TESTS"
# The native core is only copied, so an empty file will do.
for c in debug release; do mkdir -p "/w/src/build/linux/core/$c"; : > "/w/src/build/linux/core/$c/libphotoscore.so"; done

mkdir -p /w/tool && cp /check/xaml-check.cs /w/tool/
dotnet build /w/tool/xaml-check.cs "${SOURCE[@]}" -o /w/tool/out -v:q -nologo
dotnet restore "$APP" "${SOURCE[@]}" -v:q
dotnet restore "$TESTS" "${SOURCE[@]}" -v:q

rc=0
for c in "$@"; do
  for p in "$APP" "$TESTS"; do
    echo "== $(basename "$p" .csproj) $c"
    # The target Compile leaves out the XAML compiler, the manifest tool and packaging, which need Windows.
    dotnet msbuild "$p" -t:Compile -p:Configuration="$c" -p:CustomAfterMicrosoftCommonTargets=/check/stand-ins.targets \
      -p:WindowsAppSDKSelfContained=false -p:WindowsAppSdkBootstrapInitialize=false -v:m -nologo \
      | sed -E 's# \[/w/src/[^]]*\]$##; s#/w/src/##g' || rc=1
  done
done
exit $rc

#!/bin/bash
# Isolate FinanceCore from app dependencies. Run from either Apple repository on a Mac with Xcode.
set -euo pipefail
cd "$(dirname "$0")/.."
test -d Sources/FinanceCore
test -d Tests/FinanceCoreTests
umask 077
jobs=${CONNOR_FINANCE_JOBS:-2}
case "$jobs" in 1|2) ;; *) echo "Expected one or two finance jobs" >&2; exit 2 ;; esac
platform=${CONNOR_FINANCE_PLATFORM:-${PWD##*/}}
case "$platform" in
    mac|connor-graph-agent-mac) platform=mac ;;
    iOS-iPadOS|connor-graph-agent-iOS-iPadOS) platform=ios ;;
    *) platform=local-$(printf '%s' "$PWD" | shasum -a 256 | cut -c1-16) ;;
esac
variant=debug
if [[ "${CONNOR_FINANCE_OPTIMIZED:-0}" = 1 ]]; then variant=release; fi
if [[ "${CONNOR_FINANCE_PERFORMANCE:-0}" = 1 ]]; then variant=performance; fi
# A single advisory lock covers the source mirror, SwiftPM and both SDK checks.
# Use the user's private temporary directory, never a global build or simulator cache.
temp=$(getconf DARWIN_USER_TEMP_DIR)
[[ -n "$temp" && -d "$temp" && -O "$temp" ]] || exit 2
cache="${temp%/}/connor-finance-validation-v1"
workspace="$cache/$platform-$variant"
for directory in "$cache" "$workspace"; do
    if ! mkdir -m 700 "$directory" 2>/dev/null; then
        [[ -d "$directory" && -O "$directory" && ! -L "$directory" ]] || exit 2
    fi
done
exec 9>>"$cache/validation.lock"
# flock is attached to the open file description shared with this shell.
# The kernel releases it on exit, including after an interrupted SSH session.
/usr/bin/perl -e 'flock(STDIN, 2) or die "finance validation lock: $!"' <&9
echo "FinanceCore $platform $variant jobs=$jobs"
if [[ "${CONNOR_FINANCE_CHECK_ATTACHMENTS:-0}" == 1 ]]; then
    bash Scripts/verify-finance-attachment-boundary.sh
fi
for tree in Sources/FinanceCore Tests/FinanceCoreTests; do
    mkdir -p "$workspace/$tree"
    [[ ! -L "$workspace/${tree%/*}" && ! -L "$workspace/$tree" ]] || exit 2
    # Mirror only these generated inputs. Keep .build and unchanged file timestamps.
    rsync -rc --delete "$tree/" "$workspace/$tree/"
done
retirement=$(mktemp -d "$workspace/retirement-state.XXXXXX")
export CONNOR_FINANCE_RETIREMENT_ROOT="$retirement"
trap 'rm -rf -- "$retirement"' EXIT
cd "$workspace"
cat > Package.swift.next <<'SWIFT'
// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "FinanceCore", platforms: [.macOS(.v14), .iOS(.v17)],
    targets: [
        .target(name: "FinanceCore"),
        .testTarget(name: "FinanceCoreTests", dependencies: ["FinanceCore"],
                    resources: [.copy("ledger-v1.json"), .copy("envelope-v1.json"), .copy("scenarios-v1.json"), .copy("operation-digests-v1.json"), .copy("posting-pages-v1.json"), .copy("blob-v1.json"), .copy("original-retirement-v1.json"), .copy("answer-evidence-v1.json"), .copy("period-report-v1.json"), .copy("claims-v1.json"), .copy("schedule-v1.json"), .copy("valuation-v1.json"), .copy("portfolio-cycle-v1.json"), .copy("entity-stream-v1.json"), .copy("entity-ledger-v1.json"), .copy("entity-refund-v1.json"), .copy("entity-source-v1.json"), .copy("receipt-fields-v1.json"), .copy("replay-v1.json"), .copy("replay-v2.json"), .copy("replay-v3.json"), .copy("replay-v4.json"), .copy("keyring-v1.json"), .copy("pull-proof-v1.json"), .copy("cash-scenarios-v1.json"), .copy("watch-v1.json"), .copy("budgets-v1.json"), .copy("trends-v1.json"), .copy("savings-v1.json"), .copy("verified-forecast-v1.json"), .copy("month-cycle-v1.json"), .copy("month-fx-v1.json"), .copy("preferences-v1.json"), .copy("device-package-v1.json"), .copy("csv-report-v1.json"), .copy("booking-intent-v1.json"), .copy("plan-intent-v1.json"), .copy("goal-intent-v1.json"), .copy("booking-reconcile-v1.json"), .copy("booking-edits-v1.json"), .copy("booking-actions-v1.json"), .copy("account-profile-v1.json"), .copy("account-boundaries-v1.json"), .copy("local-books-v1.json"), .copy("repair-proof-v1.json"), .copy("local-draft-v1.json"), .copy("import-resume-v1.json"), .copy("import-batch-v1.json"), .copy("chunked-v1.json"), .copy("package-v1.json"), .copy("original-interop-v1.json"), .copy("original-backup-v1.json"), .copy("backup-v1.json"), .copy("workbook-v1.json"), .copy("receipt-pair-v1.json"), .copy("portfolio-fx-v1.json"), .copy("bank-v1.csv"), .copy("wechat-v1.csv"), .copy("alipay-v1.csv"), .copy("interop")])
    ]
)
SWIFT
if cmp -s Package.swift.next Package.swift; then
    rm -f Package.swift.next
else
    mv -f Package.swift.next Package.swift
fi
test_args=(--jobs "$jobs" -Xswiftc -DFINANCE_ISOLATED_TESTS --xunit-output "${CONNOR_FINANCE_XUNIT_PATH:-$workspace/finance-results.xml}")
if [[ "$variant" != debug ]]; then test_args+=(-c release -Xswiftc -enable-testing); fi
if [[ "$variant" = performance ]]; then
    swift test "${test_args[@]}" -Xswiftc -DFINANCE_PERFORMANCE --filter FinancePerformanceTests
    exit 0
fi
if [[ -n "${CONNOR_FINANCE_TEST_FILTER:-}" ]]; then
    test_args+=(--filter "$CONNOR_FINANCE_TEST_FILTER")
fi
# Xcode SwiftPM may retain an old embedded resource bundle in its test wrapper.
# Prefer this task's freshly built bundle; other SwiftPM layouts fall back normally.
resource_config=Debug
if [[ "$variant" != debug ]]; then resource_config=Release; fi
export PACKAGE_RESOURCE_BUNDLE_PATH="$workspace/.build/out/Products/$resource_config"
if [[ "${CONNOR_FINANCE_SKIP_TESTS:-0}" != 1 ]]; then swift test "${test_args[@]}"; fi
if [[ "${CONNOR_FINANCE_CORE_ONLY:-0}" = 1 ]]; then exit 0; fi
for sdk in iphoneos iphonesimulator; do
    target=arm64-apple-ios17.0
    if [[ $sdk = iphonesimulator ]]; then target=$target-simulator; fi
    xcrun --sdk "$sdk" swiftc -j "$jobs" -swift-version 6 -parse-as-library -emit-library -module-name FinanceCore -package-name FinanceCore \
        -target "$target" -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" Sources/FinanceCore/*.swift -o "$sdk.dylib"
    xcrun vtool -show-build "$sdk.dylib"
    # Exercise the protected branch and sync views in addition to the release module.
    xcrun --sdk "$sdk" swiftc -j "$jobs" -swift-version 6 -parse-as-library -typecheck -DFINANCE_ISOLATED_TESTS \
        -module-name FinanceCore -package-name FinanceCore -target "$target" \
        -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" Sources/FinanceCore/*.swift
    echo "Checked isolated finance views for $sdk"
done

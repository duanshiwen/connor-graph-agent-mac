#!/bin/bash
# Isolate FinanceCore from app dependencies. Run from either Apple repository on a Mac with Xcode.
set -euo pipefail
cd "$(dirname "$0")/.."
test -d Sources/FinanceCore
test -d Tests/FinanceCoreTests
workspace="$(mktemp -d "${TMPDIR:-/tmp}/connor-finance.XXXXXXXX")"
trap 'rm -rf -- "$workspace"' EXIT
mkdir -p "$workspace/Sources" "$workspace/Tests"
cp -R Sources/FinanceCore "$workspace/Sources/"
cp -R Tests/FinanceCoreTests "$workspace/Tests/"
cd "$workspace"
cat > Package.swift <<'SWIFT'
// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "FinanceCore", platforms: [.macOS(.v14), .iOS(.v17)],
    targets: [
        .target(name: "FinanceCore"),
        .testTarget(name: "FinanceCoreTests", dependencies: ["FinanceCore"],
                    resources: [.copy("ledger-v1.json"), .copy("envelope-v1.json"), .copy("scenarios-v1.json"), .copy("operation-digests-v1.json"), .copy("posting-pages-v1.json"), .copy("blob-v1.json"), .copy("claims-v1.json"), .copy("schedule-v1.json"), .copy("valuation-v1.json"), .copy("portfolio-cycle-v1.json"), .copy("entity-stream-v1.json"), .copy("entity-ledger-v1.json"), .copy("entity-refund-v1.json"), .copy("entity-source-v1.json"), .copy("receipt-fields-v1.json"), .copy("replay-v1.json"), .copy("replay-v2.json"), .copy("replay-v3.json"), .copy("replay-v4.json"), .copy("keyring-v1.json"), .copy("pull-proof-v1.json"), .copy("cash-scenarios-v1.json"), .copy("watch-v1.json"), .copy("budgets-v1.json"), .copy("trends-v1.json"), .copy("savings-v1.json"), .copy("verified-forecast-v1.json"), .copy("month-cycle-v1.json"), .copy("month-fx-v1.json"), .copy("preferences-v1.json"), .copy("device-package-v1.json"), .copy("csv-report-v1.json"), .copy("booking-intent-v1.json"), .copy("plan-intent-v1.json"), .copy("goal-intent-v1.json"), .copy("booking-reconcile-v1.json"), .copy("booking-edits-v1.json"), .copy("booking-actions-v1.json"), .copy("account-profile-v1.json"), .copy("account-boundaries-v1.json"), .copy("local-books-v1.json"), .copy("repair-proof-v1.json"), .copy("local-draft-v1.json"), .copy("import-resume-v1.json"), .copy("import-batch-v1.json"), .copy("chunked-v1.json"), .copy("package-v1.json"), .copy("original-interop-v1.json"), .copy("original-backup-v1.json"), .copy("backup-v1.json"), .copy("workbook-v1.json"), .copy("receipt-pair-v1.json"), .copy("portfolio-fx-v1.json"), .copy("bank-v1.csv"), .copy("wechat-v1.csv"), .copy("alipay-v1.csv"), .copy("interop")])
    ]
)
SWIFT
if [[ "${CONNOR_FINANCE_PERFORMANCE:-0}" = 1 ]]; then
    swift test -c release -Xswiftc -enable-testing -Xswiftc -DFINANCE_ISOLATED_TESTS -Xswiftc -DFINANCE_PERFORMANCE --filter FinancePerformanceTests
    exit 0
fi
if [[ "${CONNOR_FINANCE_OPTIMIZED:-0}" = 1 ]]; then
    swift test -c release -Xswiftc -enable-testing -Xswiftc -DFINANCE_ISOLATED_TESTS
else
    swift test -Xswiftc -DFINANCE_ISOLATED_TESTS
fi
for sdk in iphoneos iphonesimulator; do
    target=arm64-apple-ios17.0
    if [[ $sdk = iphonesimulator ]]; then target=$target-simulator; fi
    xcrun --sdk "$sdk" swiftc -swift-version 6 -parse-as-library -emit-library -module-name FinanceCore -package-name FinanceCore \
        -target "$target" -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" Sources/FinanceCore/*.swift -o "$sdk.dylib"
    xcrun vtool -show-build "$sdk.dylib"
    # Exercise the protected branch and sync views in addition to the release module.
    xcrun --sdk "$sdk" swiftc -swift-version 6 -parse-as-library -typecheck -DFINANCE_ISOLATED_TESTS \
        -module-name FinanceCore -package-name FinanceCore -target "$target" \
        -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" Sources/FinanceCore/*.swift
    echo "Checked isolated finance views for $sdk"
done

#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d /tmp/connor-finance-attachment.XXXXXXXX)"
trap 'rm -rf -- "$tmp"' EXIT
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation
let root=URL(fileURLWithPath:CommandLine.arguments[1])
let dir=root.appendingPathComponent("ordinary.pages")
try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
let file=dir.appendingPathComponent("ordinary.txt")
for text in ["","test","ordinary finance user message","CNFB text","CNFRnot1"] {
    try Data(text.utf8).write(to:file)
    precondition(FinanceAttachmentBoundary.allows(file))
    precondition(FinanceAttachmentBoundary.allows(dir))
}
for prefix in ["cnfb","cnfc","cnfd","cnfe","cnfk","cnfm","cnft","cnfo","cnfp","cnfr","cnfz"] {
    let name=dir.appendingPathComponent("synthetic."+prefix.uppercased()+".partial")
    precondition(FinanceAttachmentBoundary.reservedName(name))
    for version in ["0001","0002","0003","0004","9999"] {
        try Data((prefix.uppercased()+version+"-private").utf8).write(to:file)
        precondition(!FinanceAttachmentBoundary.allows(file))
        precondition(!FinanceAttachmentBoundary.allows(dir))
    }
}
for tag in ["CNFM0001","CNFT0001"] {
    for start in ["["," \n[ \t","\u{feff}["] {
        try Data((start+"\""+tag+"\",\"synthetic-only\"]").utf8).write(to:file)
        precondition(!FinanceAttachmentBoundary.allows(file))
        precondition(!FinanceAttachmentBoundary.allows(dir))
    }
}
try Data(#"["CNF\u004d0001","synthetic-only"]"#.utf8).write(to:file)
precondition(!FinanceAttachmentBoundary.allows(file))
precondition(FinanceAttachmentBoundary.reservedName(root.appendingPathComponent("ConnorFinance/a.txt")))
precondition(FinanceAttachmentBoundary.reservedName(root.appendingPathComponent("ConnorFinanceRetirements/a.txt")))
try FileManager.default.removeItem(at:file)
try FileManager.default.createSymbolicLink(at:file,withDestinationURL:dir)
precondition(!FinanceAttachmentBoundary.allows(dir))
print("Finance attachment signatures, package contents, links and ordinary controls passed")
SWIFT
swiftc -j 2 -swift-version 6 Sources/ConnorGraphAppSupport/FinanceAttachmentBoundary.swift "$tmp/main.swift" -o "$tmp/gate"
"$tmp/gate" "$tmp"

if [[ -f FinanceAgentArtifactProbe.swift ]]; then swift -j 2 FinanceAgentArtifactProbe.swift; fi

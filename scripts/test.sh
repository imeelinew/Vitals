#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
mkdir -p build
# Use in-memory applications. Never link the process terminator or AX window closer.
swiftc Vitals/{RunningAppInfo,MemoryPressureSection,AppListSection,WorkspaceButtons,WindowGeometry}.swift \
    Tests/main.swift -o build/VitalsChecks
build/VitalsChecks

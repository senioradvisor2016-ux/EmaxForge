#!/bin/bash
# Compile EmaxBankCheck and run it: Scripts/EmaxBankCheck/run.sh <command> <args...>
set -e
cd "$(dirname "$0")/../.."
BIN="${TMPDIR:-/tmp}/emaxbankcheck"
swiftc -O -o "$BIN" Sources/Models/EmaxBank.swift Sources/Services/EmaxBankBuilder.swift Sources/Services/EmaxBankReport.swift Scripts/EmaxBankCheck/main.swift
"$BIN" "$@"

#!/bin/bash
# Bank layout check against a disk written by an EMAX II (expects the 239 MB HD00.hda
# layout: 100 banks incl. "Cow" and "CONDEM GUIDE").
# Usage: Scripts/BankLayoutCheck/run.sh /path/to/HD00.hda Resources/emax2_os.bin
set -e
cd "$(dirname "$0")/../.."
S=Sources
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
swiftc -o "$WORK/check" $S/Services/EmaxIIFormatter.swift $S/Services/BankImporter.swift \
  $S/Services/BankExporter.swift $S/Services/BankExtractor.swift $S/Services/DiskVerifier.swift \
  $S/Services/BootDiskValidator.swift $S/Models/EmaxIIFileSystem.swift $S/Services/BankManager.swift \
  $S/Services/DiskFormatter.swift Scripts/BankLayoutCheck/main.swift
mkdir "$WORK/w"
"$WORK/check" "$1" "$2" "$WORK/w"

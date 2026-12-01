#!/usr/bin/env bash
# Every rebuild changes the ad-hoc signature, so Full Disk Access must be granted again afterwards.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p bin
swiftc -O -o bin/icloud-tabs Sources/main.swift
codesign --force --sign - --identifier dev.gil.icloud-tabs bin/icloud-tabs
echo "Built $(pwd)/bin/icloud-tabs"

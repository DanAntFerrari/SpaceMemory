#!/bin/zsh
set -eu
cd "$(dirname "$0")/../.."
mkdir -p build/pairtest
cat Sources/SpaceMemoryCore/WindowManager.swift Tests/Split/Scenarios.inc > build/pairtest/WindowManager.swift
swiftc Sources/SpaceMemoryCore/{ParkingMonitor,Peripheral,DisplayMenu,Support,EventTap,ShakeDetector,WindowCapture}.swift build/pairtest/WindowManager.swift Tests/Split/main.swift -o build/checkPair
build/checkPair

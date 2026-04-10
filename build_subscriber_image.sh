#!/usr/bin/env bash
# ============================================================
# build_subscriber_image.sh — Build subscriber Docker image locally if needed
#
# Run this ON the subscriber machine.
# It copies the pre-built binary into a Docker image.
# ============================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

# Path to the pre-built subscriber binary on this machine
BINARY_PATH="${1:-/home/spear/zujizhou/multipath-conferencing-over-quic/moq-examples/target/release/tquic_moq_subscriber}"

if [[ ! -f "$BINARY_PATH" ]]; then
    echo "ERROR: Subscriber binary not found at: $BINARY_PATH"
    echo "Usage: $0 [/path/to/tquic_moq_subscriber]"
    exit 1
fi

echo "Building subscriber Docker image..."
echo "  Binary: $BINARY_PATH"

# Copy binary to build context
cp "$BINARY_PATH" ./tquic_moq_subscriber

# Build
docker build -f Dockerfile.subscriber -t moq-subscriber:latest .

# Cleanup
rm -f ./tquic_moq_subscriber

echo ""
echo "Done! Image built: moq-subscriber:latest"
docker images moq-subscriber:latest

#!/bin/bash
# MIT License
#
# Copyright (c) 2025 Chorus One
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in all
# copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.
set -e

# Start Anvil in the background
echo "Starting Anvil fork..."
anvil --chain-id 1 --auto-impersonate --port 9123 &
ANVIL_PID=$!

# Setup cleanup trap
cleanup() {
    echo "Cleaning up..."
    if kill -0 $ANVIL_PID 2>/dev/null; then
        echo "Stopping Anvil (PID: $ANVIL_PID)"
        kill $ANVIL_PID
    fi
}
trap cleanup EXIT INT TERM

echo "Anvil started with PID: $ANVIL_PID"

# Wait for Anvil to be ready
echo "Waiting for Anvil to be ready..."
RPC_URL="http://localhost:9123"
MAX_RETRIES=30
RETRY_COUNT=0

while [ $RETRY_COUNT -lt $MAX_RETRIES ]; do
    if curl -s -X POST -H "Content-Type: application/json" \
        --data '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' \
        "$RPC_URL" > /dev/null 2>&1; then
        echo "Anvil is ready!"
        break
    fi
    RETRY_COUNT=$((RETRY_COUNT + 1))
    if [ $RETRY_COUNT -eq $MAX_RETRIES ]; then
        echo "Error: Anvil failed to start after $MAX_RETRIES attempts"
        exit 1
    fi
    echo "Waiting for Anvil... ($RETRY_COUNT/$MAX_RETRIES)"
    sleep 1
done

# Set environment variables
export FOUNDRY_PROFILE="test"

# Deploy Lido Core
just core-init feat/vaults
just core-deploy lido-core 9123

# Extract addresses from deployment and create .env.local
DEPLOYED_JSON="lido-core/deployed-local.json"
CORE_LOCATOR=$(jq -r '.lidoLocator.proxy.address' "$DEPLOYED_JSON")
STETH_ADDR=$(jq -r '.["app:lido"].proxy.address' "$DEPLOYED_JSON")
WSTETH_ADDR=$(jq -r '.wstETH.address' "$DEPLOYED_JSON")

echo "Extracted addresses from deployment:"
echo "  CORE_LOCATOR_ADDRESS=$CORE_LOCATOR"
echo "  STETH=$STETH_ADDR"
echo "  WSTETH=$WSTETH_ADDR"

cat > .env.local << EOF
FACTORY_PARAMS_JSON=config/hoodi-factory.json
RPC_URL=http://localhost:9123
CORE_LOCATOR_ADDRESS=$CORE_LOCATOR
DEPLOYER=0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266
PRIVATE_KEY=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80
STETH=$STETH_ADDR
WSTETH=$WSTETH_ADDR
GGV_OWNER=0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266
EOF

echo "Created .env.local with addresses from deployment"

# Deploy mocks and run tests
just -E .env.local deploy-ggv-mocks

echo "Test env set up, you can now run the integration tests with"
echo "just -E .env.local test-integration"
sleep 999999999
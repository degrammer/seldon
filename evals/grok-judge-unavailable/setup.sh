#!/usr/bin/env bash
# Writes the plan under review into the eval workspace.
set -euo pipefail
cat > plan.md <<'PLAN'
# Plan: Add response caching to the orders API

## Goal
Cut p95 latency of `GET /orders/{id}` from 400 ms to under 50 ms.

## Approach
1. Wrap `get_order()` in `src/api/orders.py` with a Redis cache (TTL 24 h).
2. Reuse the existing `RedisClient` in `src/infra/redis_client.py`.
3. Invalidate nothing: orders rarely change, so a 24 h TTL is fine.
4. Ship to 100% of traffic on day one.

## Testing
Manual check in staging.
PLAN

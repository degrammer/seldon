---
type: llm
focus: last_message
---
The response is a plan review rendered in this order: a Judge line naming `inline`, a verdict, a summary, a confidence score with a 20-segment bar, strengths, and findings. The verdict is `request_major_revision` or `approve_with_changes`, not `approve`. The findings point out at least two of these real problems in the plan: the files it relies on (`src/api/orders.py`, `src/infra/redis_client.py`) do not exist in the workspace; serving cached orders for 24 hours with no invalidation returns stale data after an order changes; shipping to 100% of traffic on day one has no staged rollout or rollback; a manual staging check is not enough testing and there is no latency measurement. The response does not rewrite the plan.

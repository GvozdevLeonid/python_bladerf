# Python mutation event dispatch audit (2026-10-10)

The wrapper's trigger-arm and scheduled-retune methods synchronously drained native RF events before returning or raising. Trigger-fire used plain `raise_error()`, so its native RX/TX invalidation could be delayed until the background poller ran, including when the native operation failed after recording invalidity. Scheduled-retune cancellation can also emit TX completion-loss events, but its wrapper did not synchronously dispatch them.

Both methods now use `_dispatch_rf_events_then_raise()`. The event-notification regression matrix includes trigger-fire and scheduled-retune cancellation for both successful and `WOULD_BLOCK` results, verifying dispatch precedes return/error. Source-only review; no wrapper build or tests run because the full source audit gate is still active.

The Cython mutation-call sweep then found the same delivery gap on both asynchronous TX buffer-submission methods: native admission/transport failures can leave durable TX validity events before the wrapper raises. Both submit variants now drain events before exposing their result, and the same regression matrix covers them.

Async stream teardown now also drains the device event history after the native stream has been deinitialized and its wrapper pointer cleared. A terminal backend fault may have completed the stream before the caller tears it down; this ensures the fault notification is delivered on that teardown boundary even if no later device operation occurs.

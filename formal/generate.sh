#!/bin/sh
# Regenerates lean/Queue.lean from packages/machine/src/machine/queue.gleam.
# LOOM names another checkout to translate, which is how the mutation checks run.
set -e
here=$(cd "$(dirname "$0")" && pwd)
loom=${LOOM:-$here/..}/packages
cd "$here/translator"
gleam build >/dev/null
stdlib=${STDLIB:-$here/translator/build/packages/gleam_stdlib}/src
q=machine/queue
gleam run -- --root "$loom/core/src" --root "$loom/machine/src" --root "$stdlib" \
  --opaque 'machine/codec.*' --opaque core/ids.mint_entry \
  --opaque core/ids.entry_id_to_string --opaque core/ids.op_id_to_string \
  --out ../lean/Queue.lean \
  $q.enqueue_steer $q.enqueue_follow_up $q.enqueue_write $q.enqueue_next_run \
  $q.cancel_queued $q.cancel_next_run $q.request_abort $q.drained_payloads

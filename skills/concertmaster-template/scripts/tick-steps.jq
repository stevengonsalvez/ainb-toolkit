# tick-steps.jq: the one validator for config tick.steps and tick.step_timeout_s, included (-L scripts) by
# tick-runner.sh (before it takes the lock) and config-check.sh, so the two cannot drift.
#   tick_timeout_ok   a whole number of seconds, 1 or more (timeout 0 means unbounded, and a fraction is not a whole second)
#   tick_steps_ok     input: the steps array (requires: optional list of tool names the step needs on PATH; `cli` is the configured fleet CLI)
# a key that is omitted or null takes its default; false is a value, not an omission
def tick_or($d): if . == null then $d else . end;
def tick_timeout_ok: type == "number" and . == floor and . >= 1;
def tick_steps_ok:
  . as $s
  | type == "array" and length > 0 and (map(.name) | unique | length) == length
    and all(.[]; (.name | type == "string" and test("\\A[a-z0-9][a-z0-9-]*\\z"))
                 and (.cmd | type == "string" and length > 0)
                 and ((.timeout_s | tick_or(1)) | tick_timeout_ok)
                 and ((.on_fail | tick_or("continue")) | IN("continue", "fail", "stop"))
                 and ((.needs | tick_or([])) | type == "array" and all(.[]; type == "string"))
                 and ((.requires | tick_or([])) | type == "array" and all(.[]; type == "string" and test("\\A[a-z0-9._-]+\\z"))))
    and ([to_entries[] | .key as $i | (.value.needs | tick_or([]))[] as $d | select(([$s[:$i][].name] | index($d)) == null)] | length == 0);

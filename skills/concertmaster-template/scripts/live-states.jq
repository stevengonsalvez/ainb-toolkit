# live-states.jq: which agent states count as a live agent. Included (-L scripts) by classify.jq and comment-fold.sh,
# so the two cannot drift. A `done` agent stays in discovery and is not live.
def live_states: ["working", "waiting", "permission", "blocked", "running"];
def live_agents: [.[]? | select(.state as $s | live_states | index($s))];

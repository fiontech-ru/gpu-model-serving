#!/usr/bin/env bash
# Run via verify.yml or reliability.yml on the GPU host.
set -Eeuo pipefail
umask 077

PROJECT_DIR=$(cd "$1" && pwd)
RESULT_DIR=$(cd "$2" && pwd)
MODE=$3
case "$MODE" in
    verify) TOTAL=1 ;;
    reliability)
        [[ ${ALLOW_DISRUPTIVE_TESTS:-false} == true ]] || exit 2
        TOTAL=5 ;;
    *) exit 2 ;;
esac
COMPOSE_FILE="$PROJECT_DIR/compose.yaml"
WAIT_TIMEOUT=${START_TIMEOUT:-1200}
REQUEST_TIMEOUT=60
SERVICES=(generation embedder reranker)
COMPOSE=(docker compose --ansi never --project-directory "$PROJECT_DIR" -f "$COMPOSE_FILE")
declare -A PORT=( [generation]="$GEN_PORT" [embedder]="$EMB_PORT" [reranker]="$RANK_PORT" )
declare -A MODEL=( [generation]="$GEN_MODEL" [embedder]="$EMB_MODEL" [reranker]="$RANK_MODEL" )

REPORT="$RESULT_DIR/report.log"
exec > >(tee "$REPORT") 2>&1

START_TIME=$SECONDS
PHASE='preflight'
PASSED=0
MUTATED=0

log() { printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
die() { log "FAIL: $*"; exit 1; }
section() { printf '\n'; log "========== $* =========="; }
pass_phase() { PASSED=$((PASSED + 1)); log "PASS: $PHASE"; }

container_id() {
    local id
    id=$("${COMPOSE[@]}" ps -a -q "$1") || return 1
    [[ -n "$id" && "$id" != *$'\n'* ]] || return 1
    printf '%s\n' "$id"
}

# Identity plus runtime state: detects unexpected recreation, restart or unhealthy peers.
identity() {
    local id
    id=$(container_id "$1") || return 1
    docker inspect --format '{{.Id}}|{{.State.StartedAt}}|{{.RestartCount}}|{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$id"
}

check_health() {
    local svc=$1 id status http
    id=$(container_id "$svc") || return 1
    status=$(docker inspect --format '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$id") || return 1
    [[ "$status" == 'running|healthy' ]] || { log "FAIL: $svc state=$status"; return 1; }
    http=$(curl --noproxy '*' -fsS --connect-timeout 5 --max-time 10 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${PORT[$svc]}/health") || return 1
    [[ "$http" == 200 ]] || { log "FAIL: $svc /health HTTP $http"; return 1; }
    log "PASS: $svc state=$status /health HTTP $http"
}

all_healthy() {
    local svc
    for svc in "${SERVICES[@]}"; do check_health "$svc" || return 1; done
}

snapshot() {
    section "Resource snapshot: $1"
    "${COMPOSE[@]}" ps -a || log 'WARN: compose ps failed'
    local svc id
    local -a ids=()
    for svc in "${SERVICES[@]}"; do
        id=$("${COMPOSE[@]}" ps -q "$svc") || continue
        [[ -n "$id" ]] && ids+=("$id")
    done
    if ((${#ids[@]})); then docker stats --no-stream "${ids[@]}" || log 'WARN: docker stats failed'; fi
    if command -v nvidia-smi >/dev/null; then
        nvidia-smi || log 'WARN: nvidia-smi failed'
    else
        log 'WARN: nvidia-smi unavailable'
    fi
    free -h || log 'WARN: free failed'
    df -h "$PROJECT_DIR" || log 'WARN: df failed'
    return 0
}

on_exit() {
    local rc=$? svc restore_failed=0
    trap - EXIT
    trap '' INT TERM HUP
    set +e
    if ((rc != 0)); then
        section "Failure diagnostics: $PHASE"
        "${COMPOSE[@]}" ps -a
        # Keep raw service logs on the target only.
        "${COMPOSE[@]}" logs --no-color --tail=100 > "$RESULT_DIR/failure-compose.log" 2>&1
        log "Diagnostics: $RESULT_DIR/failure-compose.log"
        if ((MUTATED)); then
            section 'Best-effort recovery (sequential)'
            for svc in "${SERVICES[@]}"; do
                if ! check_health "$svc"; then
                    "${COMPOSE[@]}" up -d --no-recreate --wait --wait-timeout "$WAIT_TIMEOUT" "$svc" || restore_failed=1
                fi
            done
            if all_healthy && ((restore_failed == 0)); then
                log 'Recovery: all services healthy (inference not retested by cleanup)'
            else
                log 'WARN: recovery not fully confirmed; manual intervention required'
            fi
        fi
    fi
    section 'SUMMARY'
    local count
    count=$(find "$RESULT_DIR" -type f -name '*.json' | wc -l)
    log "Response files: $count"
    log "Completed scenarios: $PASSED/$TOTAL"
    log "Elapsed: $((SECONDS - START_TIME)) s"
    if ((rc == 0 && PASSED == TOTAL)) && {
        [[ "$MODE" == verify && "$count" == 6 ]] || [[ "$MODE" == reliability && "$count" == 27 ]]
    }; then
        log 'OVERALL RESULT: PASSED'
    else
        log "OVERALL RESULT: FAILED (phase=$PHASE)"
        ((rc != 0)) || rc=1
    fi
    log "Evidence directory: $RESULT_DIR"
    log "Report: $REPORT"
    log "Exit code: $rc"
    exit "$rc"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

run_inference() {
    local svc=$1 dir=$2 endpoint payload meta http elapsed file
    file="$dir/$svc.json"
    case "$svc" in
        generation)
            endpoint='chat/completions'
            payload='{"messages":[{"role":"user","content":"What is Docker? Answer in one sentence."}],"max_tokens":64,"temperature":0}' ;;
        embedder)
            endpoint='embeddings'
            payload='{"input":"query: Что такое Docker?","encoding_format":"float"}' ;;
        reranker)
            endpoint='rerank'
            payload='{"query":"Что такое Docker?","documents":["Москва является столицей России.","Docker позволяет запускать приложения в контейнерах.","Docker позволяет изолировать приложения."],"top_n":3}' ;;
        *) return 1 ;;
    esac

    payload=$(python3 -c 'import json, sys; print(json.dumps(dict(json.loads(sys.argv[1]), model=sys.argv[2])))' \
        "$payload" "${MODEL[$svc]}") || return 1
    log "Request: $svc POST /v1/$endpoint"
    meta=$(curl --noproxy '*' --silent --show-error --fail-with-body \
        --connect-timeout 5 --max-time "$REQUEST_TIMEOUT" \
        -H 'Content-Type: application/json' -d "$payload" \
        -o "$file" -w '%{http_code} %{time_total}' \
        "http://127.0.0.1:${PORT[$svc]}/v1/$endpoint") || {
        log "FAIL: $svc curl (HTTP/time: ${meta:-unavailable})"; return 1;
    }
    read -r http elapsed <<< "$meta"
    [[ "$http" == 200 ]] || { log "FAIL: $svc HTTP $http"; return 1; }

    python3 - "$svc" "$file" "${MODEL[$svc]}" <<'PY' || return 1
import json
import math
import sys

service, path, model = sys.argv[1:]

def require(condition, message):
    if not condition:
        raise ValueError(message)

try:
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
    require(isinstance(data, dict) and "error" not in data, "API error or invalid response")
    if service != "reranker" or "model" in data:
        require(data["model"] == model, "Unexpected model")

    if service == "generation":
        choice = data["choices"][0]
        content = choice["message"]["content"]
        require(isinstance(content, str) and bool(content.strip()), "Empty generation")
        print(f"Generation: {content.strip()[:160]!r}; finish_reason={choice.get('finish_reason')}")
    elif service == "embedder":
        vector = data["data"][0]["embedding"]
        require(isinstance(vector, list) and len(vector) == 384, "Expected 384 dimensions")
        require(all(type(x) in (int, float) and math.isfinite(x) for x in vector), "Invalid vector values")
        require(any(x != 0 for x in vector), "Zero vector")
        print(f"Embedding: dimensions={len(vector)}, finite=True, nonzero=True")
    else:
        results = data["results"]
        require(isinstance(results, list) and len(results) == 3 and all(type(r["index"]) is int for r in results) and {r["index"] for r in results} == {0, 1, 2}, "Invalid rerank indices")
        scores = {r["index"]: r["relevance_score"] for r in results}
        require(all(type(x) in (int, float) and math.isfinite(x) for x in scores.values()), "Invalid scores")
        require(all(results[i]["relevance_score"] >= results[i+1]["relevance_score"] for i in range(2)), "Results are not sorted")
        require(min(scores[1], scores[2]) > scores[0] and results[-1]["index"] == 0, "Irrelevant document not ranked last")
        print("Reranker: " + ", ".join(f"index={r['index']} score={r['relevance_score']:.8g}" for r in results))
except (OSError, ValueError, TypeError, KeyError, IndexError) as exc:
    print(f"FAIL: {service} response validation: {exc}", file=sys.stderr)
    sys.exit(1)
PY
    log "PASS: $svc HTTP $http (${elapsed}s), response validated"
}

# Launch all selected API requests concurrently, wait for every child,
# and print results in deterministic order. Each phase has its own artifacts.
parallel_inference() {
    local label=$1 svc pid failed=0
    shift
    local dir="$RESULT_DIR/$label"
    local -a names=("$@")
    local -a pids=()
    mkdir -p "$dir" || return 1
    log "Parallel inference: $label [${names[*]}]"
    for svc in "${names[@]}"; do
        run_inference "$svc" "$dir" > "$dir/$svc.log" 2>&1 &
        pids+=("$!")
    done
    for pid in "${pids[@]}"; do
        if ! wait "$pid"; then failed=1; fi
    done
    for svc in "${names[@]}"; do cat "$dir/$svc.log" || failed=1; done
    if ((failed)); then log "FAIL: $label"; return 1; fi
    log "PASS: $label"
}

check_stopped() {
    local svc=$1 id state rc=0 http
    id=$(container_id "$svc") || return 1
    state=$(docker inspect --format '{{.State.Status}}' "$id") || return 1
    [[ "$state" == exited ]] || { log "FAIL: $svc expected exited, got $state"; return 1; }
    http=$(curl --noproxy '*' -sS --connect-timeout 3 --max-time 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${PORT[$svc]}/health") || rc=$?
    # A stopped, locally published port should refuse a connection.
    [[ "$rc" == 7 && "$http" == 000 ]] || { log "FAIL: $svc expected connection refused (curl=7, HTTP=000), got curl=$rc HTTP=$http"; return 1; }
    log "PASS: $svc stopped; connection refused as expected (curl=$rc, HTTP=$http)"
}

isolation_recovery() {
    local target=$1 svc current peer_job start up_rc=0 probe_rc=0
    local -a peers=()
    local -A before=()
    PHASE="isolation-and-recovery-$target"
    section "$PHASE"
    for svc in "${SERVICES[@]}"; do
        if [[ "$svc" != "$target" ]]; then
            peers+=("$svc")
            before[$svc]=$(identity "$svc") || die "Cannot record identity of $svc"
        fi
    done
    MUTATED=1
    "${COMPOSE[@]}" stop -t 30 "$target" || die "Cannot stop $target"
    check_stopped "$target" || die "$target did not stop cleanly"
    for svc in "${peers[@]}"; do check_health "$svc" || die "Peer $svc unhealthy"; done
    parallel_inference "$target-stopped" "${peers[@]}" || die 'Inference failed with peer stopped'

    for svc in "${peers[@]}"; do
        current=$(identity "$svc") || die "Cannot inspect $svc"
        [[ "$current" == "${before[$svc]}" ]] || die "$svc changed during isolation"
    done

    log "Recovering $target; launching peer requests around startup"
    start=$SECONDS
    parallel_inference "$target-recovery-window" "${peers[@]}" &
    peer_job=$!
    "${COMPOSE[@]}" up -d --no-recreate --wait --wait-timeout "$WAIT_TIMEOUT" "$target" || up_rc=$?
    log "Recovery command: $target exit=$up_rc elapsed=$((SECONDS - start))s"
    wait "$peer_job" || probe_rc=$?
    ((up_rc == 0 && probe_rc == 0)) || die "Recovery or peer inference failed for $target"

    all_healthy || die 'Services not healthy after recovery'
    parallel_inference "$target-recovered" "${SERVICES[@]}" || die 'Inference failed after recovery'
    for svc in "${peers[@]}"; do
        current=$(identity "$svc") || die "Cannot inspect $svc"
        [[ "$current" == "${before[$svc]}" ]] || die "$svc was restarted/recreated or changed health state"
        log "PASS: peer $svc identity, start time, restart count and final health unchanged"
    done
    pass_phase
}

section "MODEL SERVING / $MODE"
if [[ "$MODE" == reliability ]]; then
    log 'WARNING: controlled service stops and full stack stop with cache retained'
fi
"${COMPOSE[@]}" version
"${COMPOSE[@]}" config --quiet || die 'Invalid Compose configuration'

PHASE='baseline'
section "$PHASE"
all_healthy || die 'Initial healthcheck failed; no services have been stopped'
for svc in "${SERVICES[@]}"; do
    id=$(container_id "$svc") || die "Cannot find $svc"
    policy=$(docker inspect --format '{{.HostConfig.RestartPolicy.Name}}' "$id") || die "Cannot inspect restart policy for $svc"
    [[ "$policy" == unless-stopped ]] || die "$svc restart policy=$policy (expected unless-stopped)"
    restarts=$(docker inspect --format '{{.RestartCount}}' "$id") || die "Cannot inspect restart count for $svc"
    image=$(docker inspect --format '{{.Config.Image}}' "$id") || die "Cannot inspect image for $svc"
    [[ "$image" == "$EXPECTED_IMAGE" ]] || die "Unexpected image: $image"
    log "$svc model=${MODEL[$svc]} image=$image restart_policy=$policy restart_count=$restarts"
done
if [[ "$MODE" == verify ]]; then
    mkdir "$RESULT_DIR/serial"
    for svc in "${SERVICES[@]}"; do
        run_inference "$svc" "$RESULT_DIR/serial" || die "Serial inference failed for $svc"
    done
fi
parallel_inference baseline "${SERVICES[@]}" || die 'Baseline inference failed'
all_healthy || die 'Baseline healthcheck failed'
snapshot baseline
pass_phase
if [[ "$MODE" == verify ]]; then
    PHASE='complete'
    exit 0
fi

for svc in "${SERVICES[@]}"; do isolation_recovery "$svc"; done

PHASE='stack-cold-start'
section "$PHASE"
MUTATED=1
"${COMPOSE[@]}" stop -t 30 "${SERVICES[@]}" || die 'Cannot stop stack'
for svc in "${SERVICES[@]}"; do check_stopped "$svc" || die "Expected $svc to be stopped"; done
start=$SECONDS
# No --parallel 1: exercise normal Compose startup of independent services.
"${COMPOSE[@]}" up -d --no-recreate --wait --wait-timeout "$WAIT_TIMEOUT" "${SERVICES[@]}" || die 'Stack startup failed'
log "Stack startup elapsed=$((SECONDS - start))s"
all_healthy || die 'Stack healthcheck failed after cold start'
parallel_inference cold-start "${SERVICES[@]}" || die 'Inference failed after cold start'
for svc in "${SERVICES[@]}"; do
    id=$(container_id "$svc") || die "Cannot inspect $svc"
    restarts=$(docker inspect --format '{{.RestartCount}}' "$id") || die "Cannot inspect $svc restart count"
    log "Final restart count: $svc=$restarts"
done
all_healthy || die 'Final healthcheck failed'
snapshot final
pass_phase
PHASE='complete'
MUTATED=0

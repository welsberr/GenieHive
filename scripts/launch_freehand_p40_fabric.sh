#!/usr/bin/env bash
set -Eeuo pipefail

# Run FreeHand behind GenieHive, with one llama.cpp service per selected P40.
# GenieHive owns upstream health probing and least-loaded route selection.
# This launcher owns server lifecycle because the GenieHive node agent does not.

SCRIPT_PATH="$(readlink -f -- "${BASH_SOURCE[0]}")"
ROOT="$(cd "$(dirname "$SCRIPT_PATH")/.." && pwd)"

usage() {
  cat <<'USAGE'
Usage: launch_freehand_p40_fabric.sh [freehand|codex|pi|bb] [harness options...]

Starts llama.cpp replicas on the selected P40s, then GenieHive control and
node services. GenieHive health probes and least-loaded routing select a
healthy replica; the selected harness connects through the configured role.

Set GENIEHIVE_VENV to the Python virtual environment used by this GenieHive
checkout. Control and node services use GENIEHIVE_VENV/bin/python.
Set P40_GPUS to a comma-separated list of 1 to 4 GPU indices (default: 2).
GPU 1 and GPU 3 are currently excluded pending cooling clearance. Selected
GPUs must be below 33 C at startup and at their existing 125 W limit. GPU 0
may be idle or have up to 256 MiB and 2% GPU utilization in background use;
other selected devices must be idle. Existing processes are never stopped.
The script does not change power limits. It stops its child services when
FreeHand exits or the script receives a termination signal.
The P40 context defaults to 262144 tokens, the largest recorded working size
for this exact model, draft and server build. Lower it with P40_CTX_SIZE.

Examples:
  GENIEHIVE_VENV=/path/to/geniehive/.venv P40_GPUS=2 \\
    ~/bin/launch_freehand_p40_fabric.sh freehand -p "Inspect this project"

Model paths, ports, model IDs, role, and keys can be set with MODEL_PATH, DRAFT_PATH,
P40_PORT_BASE, GENIEHIVE_PORT, GENIEHIVE_NODE_PORT, FREEHAND_ROLE,
GENIEHIVE_MODEL_ALIAS, GENIEHIVE_MODEL_IDS, GENIEHIVE_CLIENT_KEY, GENIEHIVE_NODE_KEY,
FREEHAND_VENV, FREEHAND_BIN, and P40_CUDA_DISABLE_FUSION (default: 1 for P40
compatibility). Set GENIEHIVE_PREFLIGHT_ONLY=1 to load and verify the routed
model, then shut down without starting a harness.
USAGE
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

HARNESS="freehand"
case "${1:-}" in
  freehand|codex|pi|bb) HARNESS="$1"; shift ;;
esac
if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  case "$HARNESS" in
    freehand) freehand --help ;;
    codex) codex --help ;;
    pi) pi --help ;;
    bb) bb --help ;;
  esac
  exit $?
fi

EVAL_ROOT="$(cd "$ROOT/.." && pwd)"
FREEHAND_ROOT="$EVAL_ROOT/freehand-eval"
[[ -n "${GENIEHIVE_VENV:-}" ]] || { echo 'Set GENIEHIVE_VENV to the GenieHive virtual environment path.' >&2; exit 2; }
PYTHON="${GENIEHIVE_VENV%/}/bin/python"
FREEHAND_VENV="${FREEHAND_VENV:-$EVAL_ROOT/freehand-venv}"
FREEHAND_BIN="${FREEHAND_BIN:-$FREEHAND_VENV/bin/freehand}"
MODEL="${MODEL_PATH:-$EVAL_ROOT/models/uncensored-20261220/Muse-Glimmer-1.5-30B-Heretic-Q4_K_M.gguf}"
DRAFT="${DRAFT_PATH:-$EVAL_ROOT/models/muse-glimmer-1.5-30b/dflash-Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf}"
SERVER="${LLAMA_SERVER_BIN:-$EVAL_ROOT/glimmer15-20261219/build/bin/llama-server}"
SERVER_DIR="$(dirname "$SERVER")"
GPU_LIST="${P40_GPUS:-2}"
PORT_BASE="${P40_PORT_BASE:-19190}"
CTX_SIZE="${P40_CTX_SIZE:-262144}"
GPU_MAX_TEMP="${P40_MAX_TEMP_C:-55}"
CONTROL_PORT="${GENIEHIVE_PORT:-8800}"
NODE_PORT="${GENIEHIVE_NODE_PORT:-8891}"
ROLE="${FREEHAND_ROLE:-freehand_coding}"
MODEL_ALIAS="${GENIEHIVE_MODEL_ALIAS:-glimmer-heretic}"
MODEL_IDS="${GENIEHIVE_MODEL_IDS:-$ROLE,$MODEL_ALIAS}"
NODE_KEY="${GENIEHIVE_NODE_KEY:-change-me-node-key}"
RUN_DIR="${GENIEHIVE_RUN_DIR:-$ROOT/state/freehand-p40}"
mkdir -p "$RUN_DIR"
chmod 700 "$RUN_DIR"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "missing command: $1"; }
need nvidia-smi
[[ -x "$PYTHON" ]] || die "GenieHive venv missing: $PYTHON"
CLIENT_KEY="${GENIEHIVE_CLIENT_KEY:-$($PYTHON -c 'import secrets; print(secrets.token_urlsafe(32))')}"
export GENIEHIVE_CLIENT_KEY="$CLIENT_KEY"
[[ -x "$SERVER" ]] || die "llama-server missing or not executable: $SERVER"
[[ -f "$MODEL" && -f "$DRAFT" ]] || die "model or draft file missing"

IFS=',' read -r -a GPUS <<< "$GPU_LIST"
(( ${#GPUS[@]} >= 1 && ${#GPUS[@]} <= 4 )) || die 'P40_GPUS must select 1 to 4 devices'
declare -A SEEN=()
for gpu in "${GPUS[@]}"; do
  [[ "$gpu" =~ ^[0-3]$ ]] || die "invalid GPU index: $gpu"
  [[ -z "${SEEN[$gpu]:-}" ]] || die "duplicate GPU index: $gpu"
  SEEN[$gpu]=1
  case "$gpu" in
    1|3) die "GPU $gpu is excluded pending cooling/fan clearance" ;;
  esac
done

# A host-context snapshot is required. Abort before model load if identity,
# power limits, preflight temperatures, or competing activity do not match.
GPU_CSV="$(nvidia-smi --query-gpu=index,uuid,pci.bus_id,name,temperature.gpu,power.limit,memory.used,utilization.gpu --format=csv,noheader,nounits)" || die 'cannot query host GPUs'
while IFS=',' read -r index uuid pci name temp power memory util; do
  index="${index// /}"; uuid="${uuid// /}"; pci="${pci// /}"; name="${name// /}"
  temp="${temp// /}"; power="${power// /}"; memory="${memory// /}"; util="${util// /}"
  [[ -n "${SEEN[$index]:-}" ]] || continue
  [[ "$name" == 'TeslaP40' ]] || die "GPU $index is not Tesla P40 ($name)"
  [[ "$power" == '125.00' ]] || die "GPU $index is not at the expected 125 W limit"
  (( temp < 33 )) || die "GPU $index is too warm for startup: ${temp}C"
  if [[ "$index" == 0 ]]; then
    (( memory < 256 && util <= 2 )) || die "GPU 0 exceeds the background activity allowance: ${memory}MiB, ${util}%"
  else
    (( memory < 512 && util == 0 )) || die "GPU $index is not idle: ${memory}MiB, ${util}%"
  fi
  printf 'Selected GPU %s %s %s at %s C / %s W\n' "$index" "$uuid" "$pci" "$temp" "$power"
done <<< "$GPU_CSV"

for p in "$CONTROL_PORT" "$NODE_PORT"; do
  if ! ( : </dev/tcp/127.0.0.1/"$p" ) 2>/dev/null; then :; else die "port $p is already occupied"; fi
done
for gpu in "${GPUS[@]}"; do
  port=$((PORT_BASE + gpu))
  if ( : </dev/tcp/127.0.0.1/"$port" ) 2>/dev/null; then die "upstream port $port is occupied"; fi
done

PIDS=()
cleanup() {
  trap - INT TERM EXIT
  for pid in "${PIDS[@]:-}"; do kill -TERM "$pid" 2>/dev/null || true; done
  for pid in "${PIDS[@]:-}"; do wait "$pid" 2>/dev/null || true; done
}
trap cleanup INT TERM EXIT

CONTROL_CFG="$RUN_DIR/control.yaml"
NODE_CFG="$RUN_DIR/node.yaml"
ROLES_CFG="$RUN_DIR/roles.yaml"
export GH_RUN_DIR="$RUN_DIR" GH_GPU_LIST="$GPU_LIST" GH_PORT_BASE="$PORT_BASE"
export GH_MODEL="$MODEL" GH_DRAFT="$DRAFT" GH_ROLE="$ROLE" GH_ALIAS="$MODEL_ALIAS" GH_MODEL_IDS="$MODEL_IDS"
export GH_CONTROL_PORT="$CONTROL_PORT" GH_NODE_PORT="$NODE_PORT" GH_NODE_KEY="$NODE_KEY"

"$PYTHON" - <<'PY'
import os, yaml
root=os.environ['GH_RUN_DIR']; gpus=[int(x) for x in os.environ['GH_GPU_LIST'].split(',')]
base=int(os.environ['GH_PORT_BASE']); role=os.environ['GH_ROLE']; alias=os.environ['GH_ALIAS']
cp=int(os.environ['GH_CONTROL_PORT']); np=int(os.environ['GH_NODE_PORT'])
model_ids=list(dict.fromkeys(x.strip() for x in os.environ['GH_MODEL_IDS'].split(',') if x.strip()))
node_key=os.environ['GH_NODE_KEY']
control={'server':{'host':'127.0.0.1','port':cp},'auth':{'client_api_keys':[os.getenv('GENIEHIVE_CLIENT_KEY','change-me-client-key')], 'node_api_keys':[node_key]},'storage':{'sqlite_path':root+'/geniehive.sqlite3'},'roles_path':root+'/roles.yaml','routing':{'health_stale_after_s':15,'default_strategy':'least_loaded','probe_interval_s':3,'probe_timeout_s':3}}
services=[]
for gpu in gpus:
  services.append({'service_id':f'p40-box/chat/{alias}/gpu{gpu}','kind':'chat','endpoint':f'http://127.0.0.1:{base+gpu}','runtime':{'engine':'llama.cpp','launcher':'external','device':f'gpu{gpu}'},'assets':[{'asset_id':alias,'loaded':True}],'state':{'health':'unknown','load_state':'loaded','accept_requests':True}})
node={'node':{'host_id':'p40-box','display_name':f'P40 FreeHand pool ({len(gpus)} GPUs)','listen_host':'127.0.0.1','listen_port':np,'address':'127.0.0.1','labels':{'runtime':'llama.cpp','topology':'single-host','gpus':','.join(map(str,gpus))}},'control_plane':{'base_url':f'http://127.0.0.1:{cp}','node_api_key':node_key,'heartbeat_interval_s':3},'inventory':{'model_roots':[os.path.dirname(os.environ['GH_MODEL'])],'cpu_threads':6,'ram_gb':128,'capabilities':{'cpu':True,'cuda':True}},'managed_runtimes':{'enabled':False},'services':services}
roles={'roles':[{'role_id':model_id,'display_name':f'Local coding model ({model_id})','description':'Health and load routed local Glimmer service pool','operation':'chat','modality':'text','prompt_policy':{},'routing_policy':{'preferred_families':[alias],'require_loaded':True}} for model_id in model_ids]}
for name,obj in [('control.yaml',control),('node.yaml',node),('roles.yaml',roles)]:
  with open(os.path.join(root,name),'w') as f: yaml.safe_dump(obj,f,sort_keys=False)
PY

# Optional same-model replicas only run on the explicitly selected healthy GPUs.
for gpu in "${GPUS[@]}"; do
  port=$((PORT_BASE + gpu))
  uuid="$(nvidia-smi -i "$gpu" --query-gpu=uuid --format=csv,noheader | tr -d '[:space:]')"
  env CUDA_VISIBLE_DEVICES="$uuid" CUDA_DEVICE_ORDER=PCI_BUS_ID \
    GGML_CUDA_DISABLE_FUSION="${P40_CUDA_DISABLE_FUSION:-1}" \
    LD_LIBRARY_PATH="$SERVER_DIR:$EVAL_ROOT/qwen4-q4-20261209/cuda-12.6/lib:$EVAL_ROOT/qwen4-q4-20261209/gcc13-sysroot/lib" "$SERVER" --model "$MODEL" --host 127.0.0.1 --port "$port" \
    --parallel 1 --threads 6 --ctx-size "$CTX_SIZE" --n-gpu-layers 99 --jinja --flash-attn on \
    --batch-size 512 --ubatch-size 256 --alias "$MODEL_ALIAS" --no-webui \
    --model-draft "$DRAFT" --spec-type draft-dflash2 --spec-draft-n-max 15 --spec-draft-ngl 99 \
    --fit off --cache-ram 0 --cache-type-k f16 --cache-type-v f16 --no-context-shift \
    --ctx-checkpoints 0 --no-cache-prompt --verbosity 3 >"$RUN_DIR/llama-gpu${gpu}.log" 2>&1 &
  PIDS+=("$!")
done

export GENIEHIVE_CONTROL_CONFIG="$CONTROL_CFG" GENIEHIVE_ROLES_CONFIG="$ROLES_CFG" PYTHONPATH="$ROOT/src"
"$PYTHON" -m uvicorn geniehive_control.main:app --host 127.0.0.1 --port "$CONTROL_PORT" >"$RUN_DIR/control.log" 2>&1 &
PIDS+=("$!")
export GENIEHIVE_NODE_CONFIG="$NODE_CFG"
"$PYTHON" -m uvicorn geniehive_node.main:app --host 127.0.0.1 --port "$NODE_PORT" >"$RUN_DIR/node.log" 2>&1 &
PIDS+=("$!")

ready=0
for _ in $(seq 1 180); do
  alive=1
  for pid in "${PIDS[@]}"; do kill -0 "$pid" 2>/dev/null || alive=0; done
  (( alive == 1 )) || die 'a server, control plane, or node exited during startup'
  if curl -fsS "http://127.0.0.1:$CONTROL_PORT/health" >/dev/null 2>&1 && \
     curl -fsS -H "X-Api-Key: $CLIENT_KEY" "http://127.0.0.1:$CONTROL_PORT/v1/cluster/services" 2>/dev/null \
       | "$PYTHON" -c 'import json,os,sys; rows=json.load(sys.stdin).get("data",[]); by_id={s.get("service_id"):s for s in rows}; alias=os.environ["GH_ALIAS"]; gpus=os.environ["GH_GPU_LIST"].split(","); required=[f"p40-box/chat/{alias}/gpu{g}" for g in gpus]; sys.exit(0 if all((by_id.get(i) or {}).get("state",{}).get("health")=="healthy" for i in required) else 1)' && \
     curl -fsS -G -H "X-Api-Key: $CLIENT_KEY" --data-urlencode "model=$ROLE" --data-urlencode 'kind=chat' \
       "http://127.0.0.1:$CONTROL_PORT/v1/cluster/routes/resolve" 2>/dev/null \
       | "$PYTHON" -c "import json,sys; d=json.load(sys.stdin); s=(d.get('resolution') or {}).get('service'); sys.exit(0 if s and (s.get('state') or {}).get('health')=='healthy' else 1)"; then
    ready=1; break
  fi
  sleep 1
done
if (( ready != 1 )); then
  printf 'No healthy GenieHive target for model IDs: %s\n' "$MODEL_IDS" >&2
  for gpu in "${GPUS[@]}"; do
    log="$RUN_DIR/llama-gpu${gpu}.log"
    if [[ -f "$log" ]]; then tail -n 12 "$log" >&2; fi
  done
  die 'model replicas did not become healthy; see the logs above and the run directory'
fi

# A listening API and healthy probe do not prove that the model can decode.
# Run one tiny routed completion before handing the endpoint to a harness.
run_inference_preflight() {
  local model_id="$1" label="$2" body
  body="$("$PYTHON" -c 'import json,sys; print(json.dumps({"model":sys.argv[1],"messages":[{"role":"user","content":"Reply with OK."}],"max_tokens":1,"stream":False}))' "$model_id")"
  if curl -fsS --max-time "${GENIEHIVE_PREFLIGHT_TIMEOUT:-180}" \
    -H "X-Api-Key: $CLIENT_KEY" -H 'Content-Type: application/json' \
    --data "$body" "http://127.0.0.1:$CONTROL_PORT/v1/chat/completions" >/dev/null; then
    printf 'Inference preflight passed: %s\n' "$label"
    return 0
  fi
  printf 'Routed inference preflight failed: %s\n' "$label" >&2
  for gpu in "${GPUS[@]}"; do
    log="$RUN_DIR/llama-gpu${gpu}.log"
    if [[ -f "$log" ]]; then tail -n 20 "$log" >&2; fi
  done
  die 'the model endpoint is not usable; see the replica logs above'
}

run_inference_preflight "$ROLE" "harness model ID $ROLE"
for gpu in "${GPUS[@]}"; do
  run_inference_preflight "p40-box/chat/$MODEL_ALIAS/gpu$gpu" "GPU $gpu replica"
done

if [[ "${GENIEHIVE_PREFLIGHT_ONLY:-0}" == 1 ]]; then
  printf 'Routed inference preflight passed for model %s; stopping services.\n' "$ROLE"
  exit 0
fi

printf 'GenieHive routed role ready: %s\n' "$ROLE"
printf 'Models registered: %s\n' "${#GPUS[@]}"
printf 'Routed API: http://127.0.0.1:%s/v1 (GenieHive role %s)\n' "$CONTROL_PORT" "$ROLE"
printf 'Logs/state: %s\n' "$RUN_DIR"

cd "${FREEHAND_WORKDIR:-$PWD}"
case "$HARNESS" in
  freehand)
    [[ -x "$FREEHAND_BIN" ]] || die "freehand executable missing: $FREEHAND_BIN (set FREEHAND_VENV or FREEHAND_BIN)"
    "$PYTHON" - "$ROLE" "$CTX_SIZE" <<'PY'
import fcntl, json, os, sys, uuid
from pathlib import Path

home = Path(os.environ.get("FREEHAND_HOME") or (Path.home() / ".freehand"))
home.mkdir(parents=True, exist_ok=True, mode=0o700)
path = home / "models.json"
with (home / "config.lock").open("a+", encoding="utf-8") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    try:
        data = json.loads(path.read_text(encoding="utf-8")) if path.exists() else {}
    except (OSError, ValueError) as exc:
        raise SystemExit(f"Cannot read FreeHand model metadata: {exc}")
    if not isinstance(data, dict) or not isinstance(data.get("models", {}), dict):
        raise SystemExit("FreeHand models.json must contain an object-valued 'models' field")
    models = data.setdefault("models", {})
    existing = models.get(sys.argv[1], {})
    if not isinstance(existing, dict):
        raise SystemExit(f"Invalid FreeHand metadata for model {sys.argv[1]}")
    models[sys.argv[1]] = {**existing, "context_window": int(sys.argv[2])}
    tmp = home / f".models.json.{os.getpid()}.{uuid.uuid4().hex[:6]}.tmp"
    tmp.write_text(json.dumps(data, indent=1, ensure_ascii=False) + "\n", encoding="utf-8")
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)
PY
    "$FREEHAND_BIN" --provider openai-chat --api-base "http://127.0.0.1:$CONTROL_PORT/v1" \
      --api-key-env GENIEHIVE_CLIENT_KEY --model "$ROLE" "$@"
    exit $?
    ;;
  codex)
    command -v codex >/dev/null 2>&1 || die 'codex is not installed on PATH'
    CODEX_HOME="$RUN_DIR/codex-home"
    mkdir -p "$CODEX_HOME"; chmod 700 "$CODEX_HOME"
    cat >"$CODEX_HOME/config.toml" <<EOF
model = "$MODEL_ALIAS"
model_provider = "geniehive_local"
model_context_window = $CTX_SIZE
model_reasoning_effort = "low"
web_search = "disabled"

[model_providers.geniehive_local]
name = "Local P40s through GenieHive"
base_url = "http://127.0.0.1:$CONTROL_PORT/v1"
wire_api = "responses"
requires_openai_auth = false
supports_websockets = false

[model_providers.geniehive_local.env_http_headers]
X-Api-Key = "GENIEHIVE_CLIENT_KEY"
EOF
    export CODEX_HOME
    codex --no-daemon "$@"
    exit $?
    ;;
  pi)
    command -v pi >/dev/null 2>&1 || die 'pi is not installed on PATH'
    PI_AGENT_DIR="$RUN_DIR/pi-agent"
    mkdir -p "$PI_AGENT_DIR"; chmod 700 "$PI_AGENT_DIR"
    cat >"$PI_AGENT_DIR/models.json" <<EOF
{"providers":{"local":{"baseUrl":"http://127.0.0.1:$CONTROL_PORT/v1","api":"openai-completions","apiKey":"$CLIENT_KEY","models":[{"id":"$ROLE","name":"GenieHive routed P40 pool","reasoning":true,"input":["text"],"contextWindow":$CTX_SIZE,"maxTokens":1400,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0}}]}}}
EOF
    PI_CODING_AGENT_DIR="$PI_AGENT_DIR" pi --provider local --model "$ROLE" "$@"
    exit $?
    ;;
  bb)
    command -v bb >/dev/null 2>&1 || die 'bb is not installed on PATH'
    printf '%s\n' 'bb must be configured to use Pi with the local model provider; use the installed isolated bb/Pi configuration and pass bb arguments.' >&2
    die 'automatic bb provider bootstrap is not implemented yet; refusing to start a differently routed agent'
    ;;
esac


#!/usr/bin/env python3
"""memgarden-shim — Ollama-API front for memgarden that runs its LLM calls on hrvl.

memgarden only speaks Ollama (`POST /api/generate` non-streaming with a JSON-schema `format`,
`GET /api/version` probe). hrvl's llama.cpp speaks OpenAI. This shim listens on 127.0.0.1:11435:
  - if hrvl is attached (no ~/.local/state/llm/hrvl-detached) and its /health answers, translate
    /api/generate into /v1/chat/completions (thinking off, schema enforced as json_schema grammar)
    and hand the reply back in Ollama shape (response / done_reason / eval_count);
  - otherwise (detached, unreachable, or an hrvl error) pass the request through to the local
    Ollama on :11434 untouched. So memgarden works with or without hrvl, and a reboot on either
    side needs no reconfiguration.
When the route flips to hrvl the local Ollama model is asked to unload (keep_alive 0), so the
RTX 5080 is free for other work (mujoco, RL) instead of holding a 12 GB model for memgarden.
Config via env: SHIM_PORT, HRVL_URL (http://hrvl-server.local:8080), OLLAMA_URL (http://127.0.0.1:11434).
"""
import json, os, sys, time, urllib.request, urllib.error
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("SHIM_PORT", "11435"))
HRVL = os.environ.get("HRVL_URL", "http://hrvl-server.local:8080").rstrip("/")
# Muse Glimmer (2026-12-20) thinks at xhigh by default and burned the whole 4096 output budget before the JSON;
# enable_thinking is not its knob. Set to "low" while hrvl serves Glimmer; leave unset for Qwen (500 on unknown field).
EFFORT = os.environ.get("SHIM_REASONING_EFFORT", "")
# Even at "low" Glimmer spends tokens thinking before the JSON; memgarden's small budgets (dedup 256,
# consolidate 1536) then hit finish=length (2026-12-21: 6 of 262). Thinking allowance added on top when EFFORT is set.
HEADROOM = int(os.environ.get("SHIM_THINK_HEADROOM", "1024"))
OLLAMA = os.environ.get("OLLAMA_URL", "http://127.0.0.1:11434").rstrip("/")
FLAG = os.path.expanduser("~/.local/state/llm/hrvl-detached")
_route = {"t": 0.0, "hrvl": False}
_last_route = None

def log(*a):
    print(time.strftime("%H:%M:%S"), *a, file=sys.stderr, flush=True)

HOLD_LOCAL_S = 60  # after an hrvl failure stay local this long; 5 s made the route flip-flop and
                   # unload/reload the local model on every retry (route log 2026-09-28 23:24)
_hold = {"until": 0.0}

def hrvl_ok():
    """cached (5 s) attach+health check; pinned to local for HOLD_LOCAL_S after an hrvl failure"""
    now = time.time()
    if now < _hold["until"]:
        return False
    if now - _route["t"] < 5:
        return _route["hrvl"]
    ok = False
    if not os.path.exists(FLAG):
        try:
            with urllib.request.urlopen(HRVL + "/health", timeout=1) as r:
                ok = b'"ok"' in r.read()
        except Exception:
            ok = False
    _route.update(t=now, hrvl=ok)
    return ok

def http_json(url, body=None, timeout=300, method=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method or ("POST" if data else "GET"),
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.status, r.read()

def unload_local(model):
    """ask the local Ollama to drop the model now (not after keep_alive) — frees the 5080"""
    try:
        http_json(OLLAMA + "/api/generate", {"model": model, "keep_alive": 0}, timeout=10)
        log("local ollama: unloaded", model)
    except Exception as e:
        log("local ollama unload skipped:", e)

MAX_GRAMMAR_STRLEN = 1500  # llama.cpp cannot build a grammar for "maxLength": 2000 ("failed to parse grammar", HTTP 400);
                           # 1000/1200/1500 parse (measured 2026-09-29). memgarden's consolidation schema uses 2000.

def clamp_schema(node):
    """copy of a JSON schema with every string maxLength capped at MAX_GRAMMAR_STRLEN"""
    if isinstance(node, dict):
        out = {k: clamp_schema(v) for k, v in node.items()}
        if isinstance(out.get("maxLength"), int) and out["maxLength"] > MAX_GRAMMAR_STRLEN:
            out["maxLength"] = MAX_GRAMMAR_STRLEN
        return out
    if isinstance(node, list):
        return [clamp_schema(v) for v in node]
    return node

def to_hrvl(req):
    """Ollama /api/generate body -> OpenAI chat body for llama.cpp"""
    opts = req.get("options") or {}
    msgs = []
    if req.get("system"):
        msgs.append({"role": "system", "content": req["system"]})
    msgs.append({"role": "user", "content": req.get("prompt", "")})
    body = {"model": "local", "messages": msgs, "stream": False,
            # Measured 2026-09-29 (same 15-chunk slice, 3 replays): at 0.1 the schema-constrained Qwen3.6
            # loops on ~25% of first attempts; memgarden's hotter retries recover them (9/9). A 0.3 floor
            # cut loops to 2/17 but also facts 86 -> 66, so the daemon's own temperature is passed through.
            "temperature": opts.get("temperature", 0.1),
            "max_tokens": int(opts.get("num_predict", 2048)),
            # Ollama applies repeat_penalty 1.1 by default; llama.cpp's default is 1.0. Without it the
            # schema-constrained Qwen3.6 fell into "one phrase repeated" loops (memgardend 2026-09-28).
            "repeat_penalty": opts.get("repeat_penalty", 1.1),
            # DRY was tried (0.8/1.75/2): loops 5/20 -> 4/20, no real gain, and one "failed to parse
            # grammar" 400 appeared with it on — left off.
            "chat_template_kwargs": {"enable_thinking": False},
            # Pin to one slot (2026-10-25, MASTER hrvl note U): ~300 background requests/day landing on any
            # free slot evicted the prompt cache of delegation runs. A busy slot 2 just queues the request.
            "id_slot": 2}
    if EFFORT:
        body["reasoning_effort"] = EFFORT
        body["max_tokens"] += HEADROOM
    for k in ("top_p", "top_k", "min_p", "seed", "stop"):  # forwarded as-is when memgarden sends them
        if k in opts:
            body[k] = opts[k]
    fmt = req.get("format")
    if isinstance(fmt, dict):
        body["response_format"] = {"type": "json_schema", "json_schema": {"name": "memgarden", "schema": clamp_schema(fmt)}}
    elif fmt == "json":
        body["response_format"] = {"type": "json_object"}
    return body

def from_hrvl(req, resp, t0):
    ch = resp["choices"][0]
    usage = resp.get("usage") or {}
    ns = int((time.time() - t0) * 1e9)
    return {"model": req.get("model", "hrvl"), "created_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "response": ch["message"].get("content") or "", "done": True,
            "done_reason": "length" if ch.get("finish_reason") == "length" else "stop",
            "context": [], "total_duration": ns, "load_duration": 0,
            "prompt_eval_count": usage.get("prompt_tokens", 0), "prompt_eval_duration": 0,
            "eval_count": usage.get("completion_tokens", 0), "eval_duration": ns}

class H(BaseHTTPRequestHandler):
    def log_message(self, *a):  # quiet default access log
        pass

    def _send(self, status, payload):
        data = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
        try:
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError) as e:
            # The caller hung up (memgardend restarted mid-request). Not an upstream failure:
            # before 2026-10-14 this raised inside the hrvl try-block, was read as "hrvl failed",
            # pinned the route to local for HOLD_LOCAL_S and failed two retain chunks on a 5080
            # that had no room for the local model.
            log("client gone before the reply was written:", e)

    def _proxy(self, body=None):
        try:
            st, data = http_json(OLLAMA + self.path, body, timeout=300, method=self.command)
            self._send(st, data)
        except urllib.error.HTTPError as e:
            self._send(e.code, e.read())
        except Exception as e:
            self._send(502, {"error": f"local ollama unreachable: {e}"})

    _last_get_log = 0.0
    def do_GET(self):
        if self.path.startswith("/v1/"):  # e.g. /v1/models from OpenAI-style clients
            return self._proxy()
        # memgarden probes /api/version every 30 s; log it at most once per 5 min so the journal shows liveness
        now = time.time()
        if now - H._last_get_log > 300:
            H._last_get_log = now
            log("probe", self.path, "->", "hrvl" if hrvl_ok() else "local")
        if self.path.startswith("/api/version") and hrvl_ok():
            return self._send(200, {"version": "0.21.2-hrvl-shim"})
        if self.path.startswith("/api/ps") and hrvl_ok():
            # memgarden's GPU prober reads (size, size_vram): vram < size = cpu-only, empty = unknown.
            # hrvl is a GPU box, so answer with one model fully resident.
            return self._send(200, {"models": [{"name": "hrvl:Qwen3.6-35B-A3B", "model": "hrvl",
                                                "size": 1, "size_vram": 1, "details": {}}]})
        self._proxy()

    def do_POST(self):
        global _last_route
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b"{}"
        try:
            req = json.loads(raw or b"{}")
        except Exception:
            req = {}
        # OpenAI-style callers (agentmemory: OPENAI_BASE_URL=http://127.0.0.1:11435/v1) — same routing,
        # body passes through untouched except thinking off + model name on the hrvl side
        if self.path.startswith("/v1/"):
            via_hrvl = hrvl_ok() and self.path.startswith("/v1/chat/completions") and not req.get("stream")
            route = "hrvl" if via_hrvl else "local"
            if route != _last_route:  # same bookkeeping as /api/generate: unload the local model on the flip to hrvl
                log("route ->", route, "(openai)")
                if route == "hrvl" and req.get("model"): unload_local(req["model"])
                _last_route = route
            if via_hrvl:
                body = dict(req); body["model"] = "local"
                rf = body.get("response_format") or {}
                if isinstance(rf.get("json_schema"), dict) and "schema" in rf["json_schema"]:
                    body["response_format"] = {**rf, "json_schema": {**rf["json_schema"], "schema": clamp_schema(rf["json_schema"]["schema"])}}
                body.setdefault("chat_template_kwargs", {})["enable_thinking"] = False
                if EFFORT:
                    body["reasoning_effort"] = EFFORT
                    for k in ("max_tokens", "max_completion_tokens"):
                        if isinstance(body.get(k), int):
                            body[k] += HEADROOM
                t0 = time.time()
                try:
                    st, data = http_json(HRVL + self.path, body, timeout=290)
                    log(f"hrvl openai {time.time()-t0:.1f}s")
                except urllib.error.HTTPError as e:
                    log(f"hrvl openai failed ({e.code}), falling back to local ollama: {e.read()[:300].decode('utf-8','ignore')}")
                    _route.update(t=time.time(), hrvl=False)
                    _hold["until"] = time.time() + HOLD_LOCAL_S
                except Exception as e:
                    log("hrvl openai failed, falling back to local ollama:", e)
                    _route.update(t=time.time(), hrvl=False)
                    _hold["until"] = time.time() + HOLD_LOCAL_S
                else:
                    return self._send(st, data)  # outside the try: a client hang-up is not an hrvl failure
            return self._proxy(req if req else None)
        use_hrvl = self.path.startswith("/api/generate") and not req.get("stream") and hrvl_ok()
        route = "hrvl" if use_hrvl else "local"
        if route != _last_route:
            log("route ->", route)
            if route == "hrvl" and req.get("model"):
                unload_local(req["model"])
            _last_route = route
        if not use_hrvl:
            return self._proxy(req if req else None)
        t0 = time.time()
        try:
            st, data = http_json(HRVL + "/v1/chat/completions", to_hrvl(req), timeout=290)
            out = from_hrvl(req, json.loads(data), t0)
            log(f"hrvl generate {time.time()-t0:.1f}s prompt={out['prompt_eval_count']} out={out['eval_count']} {out['done_reason']}")
        except urllib.error.HTTPError as e:
            body = e.read()[:300].decode("utf-8", "ignore")
            log(f"hrvl failed ({e.code}), falling back to local ollama: {body}")
            _route.update(t=time.time(), hrvl=False)  # avoid re-trying hrvl for the next 5 s
            _hold["until"] = time.time() + HOLD_LOCAL_S
            self._proxy(req)
        except Exception as e:
            log("hrvl failed, falling back to local ollama:", e)
            _route.update(t=time.time(), hrvl=False)
            _hold["until"] = time.time() + HOLD_LOCAL_S
            self._proxy(req)
        else:
            capture(req, out)
            self._send(200, out)  # outside the try: a client hang-up is not an hrvl failure

# Opt-in capture for model swaps (MASTER_ORCA 2026-12-06): while ~/.local/state/llm/shim-capture/ exists, keep up to
# 2000 {request, reply} pairs (raised 12-08 for 9B distillation data) there so a candidate model can be replayed on real memgarden traffic. rmdir to stop.
CAPTURE = os.path.expanduser("~/.local/state/llm/shim-capture")
def capture(req, out):
    try:
        if os.path.isdir(CAPTURE) and len(os.listdir(CAPTURE)) < 2000:
            with open(os.path.join(CAPTURE, f"{time.time():.3f}.json"), "w") as f:
                json.dump({"request": req, "reply": out}, f)
    except OSError as e:
        log("capture skipped:", e)

if __name__ == "__main__":
    log(f"memgarden-shim on 127.0.0.1:{PORT}  hrvl={HRVL}  ollama={OLLAMA}")
    ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()

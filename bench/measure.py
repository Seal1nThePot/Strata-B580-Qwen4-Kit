"""Benchmark a running local Strata service. Only aggregate counters go to stdout."""
import argparse
import json
import time
import urllib.request
from pathlib import Path

TASKS = json.loads(Path(__file__).with_name("tasks.json").read_text(encoding="utf-8"))


def request(args, messages, seed):
    body = dict(model=args.model, messages=messages, stream=True,
                stream_options={"include_usage": True}, max_tokens=args.limit,
                reasoning_effort="xhigh", top_k=args.top_k, top_p=0.95,
                presence_penalty=0.12, seed=seed)
    if args.fixed:
        body["temperature"] = 0.65
    if not args.adaptive:
        body["reasoning_budget_tokens"] = 262152
    req = urllib.request.Request(
        f"http://127.0.0.1:{args.port}/v1/chat/completions",
        json.dumps(body).encode(), {"Content-Type": "application/json"})
    start = time.perf_counter()
    first = answer_start = finish = None
    usage, timings, answer = {}, {}, []
    with urllib.request.urlopen(req, timeout=1200) as response:
        for line in response:
            if not line.startswith(b"data:"):
                continue
            if line[5:].strip() == b"[DONE]":
                break
            event = json.loads(line[5:])
            if event.get("error"):
                raise RuntimeError(event["error"])
            usage = event.get("usage") or usage
            timings = event.get("timings") or timings
            for choice in event.get("choices", []):
                finish = choice.get("finish_reason") or finish
                d = choice.get("delta") or {}
                if d.get("content") or d.get("reasoning_content") or d.get("reasoning"):
                    first = first or time.perf_counter()
                if d.get("content"):
                    answer_start = answer_start or time.perf_counter()
                    answer.append(d["content"])
    end = time.perf_counter()
    if first is None or not finish or not usage:
        raise RuntimeError("Incomplete SSE response")
    n = usage["completion_tokens"]
    r = usage.get("completion_tokens_details", {}).get("reasoning_tokens")
    offered = timings.get("draft_n")
    accepted = timings.get("draft_n_accepted")
    stats = dict(seed=seed, prompt=usage["prompt_tokens"], tokens=n, reasoning=r,
                 finish=finish, answer_chars=sum(map(len, answer)),
                 wall_s=end-start, ttft_s=first-start, wall_tps=n/(end-start),
                 client_tps=(n-1)/(end-first), engine_tps=timings.get("predicted_per_second"),
                 draft_n=offered, accepted=accepted,
                 first_answer_s=answer_start-start if answer_start else None)
    return stats, "".join(answer), start, end


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["series", "calibration", "code", "math"])
    parser.add_argument("--model")
    parser.add_argument("--port", type=int, default=8095)
    parser.add_argument("--limit", type=int, default=16384)
    parser.add_argument("--top-k", type=int, default=20)
    parser.add_argument("--fixed", action="store_true", help="Set temperature=0.65")
    parser.add_argument("--adaptive", action="store_true", help="Use server reasoning budget")
    parser.add_argument("--reference", type=Path, help="Local UTF-8 text for the first task")
    parser.add_argument("--answers", type=Path, help="Optional directory for local final answers")
    args = parser.parse_args()
    if not args.model:
        with urllib.request.urlopen(f"http://127.0.0.1:{args.port}/v1/models", timeout=30) as response:
            args.model = json.load(response)["data"][0]["id"]

    def user(q):
        return {"role": "user", "content": q}

    def emit(label, result):
        row, text = result[:2]
        print(json.dumps(dict(label=label, **row)), flush=True)
        if args.answers:
            args.answers.mkdir(parents=True, exist_ok=True)
            with (args.answers / (label+".md")).open("x", encoding="utf-8") as out:
                out.write(text)
        return text

    if args.mode == "series":
        emit("warm", request(args, [user(TASKS["calibration"][0])], 7140))
        messages = [{"role": "system", "content": TASKS["system"]}]
        for i, question in enumerate(TASKS["series"], 1):
            if i == 1 and args.reference:
                question = "Project Reference Materials:\n"+args.reference.read_text(
                    encoding="utf-8")+"\n\n"+question
            messages.append(user(question))
            text = emit(f"R{i}", request(args, messages, 4200+i))
            messages.append({"role": "assistant", "content": text})
    else:
        questions = TASKS["calibration"]
        seed = 6409
        if args.mode != "calibration":
            questions = [TASKS["code"] if args.mode == "code" else questions[0]]*6
            seed = 7140
        for i, q in enumerate(questions):
            emit(f"T{i}", request(args, [user(q)], seed+i))


if __name__ == "__main__":
    main()

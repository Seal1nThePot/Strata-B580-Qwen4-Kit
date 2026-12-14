import io
import json
import unittest
from types import SimpleNamespace
from unittest.mock import patch

from measure import request


class TestRequest(unittest.TestCase):
    def send(self, fixed, adaptive):
        events = [{"choices": [{"delta": {"reasoning_content": "x"}}]},
                  {"choices": [{"delta": {"content": "y"}, "finish_reason": "stop"}]},
                  {"usage": {"completion_tokens": 2, "prompt_tokens": 4,
                             "completion_tokens_details": {"reasoning_tokens": 1}},
                   "timings": {"predicted_per_second": 2}}]
        stream = io.BytesIO(("".join("data: "+json.dumps(e)+"\n" for e in events)
                             +"data: [DONE]\n").encode())
        args = SimpleNamespace(model="test", port=8095, limit=16384,
                               fixed=fixed, adaptive=adaptive, top_k=20)
        with patch("urllib.request.urlopen", return_value=stream) as url, \
             patch("time.perf_counter", side_effect=[0, 1, 1.5, 2]):
            row, text, _, _ = request(args, [], 1)
        self.assertEqual(text, "y")
        self.assertEqual(row["reasoning"], 1)
        self.assertEqual(row["ttft_s"], 1)
        self.assertEqual(row["wall_tps"], 1)
        self.assertEqual(row["client_tps"], 1)
        return json.loads(url.call_args.args[0].data)

    def test_annealing(self):
        body = self.send(False, False)
        self.assertNotIn("temperature", body)
        self.assertEqual(body["reasoning_budget_tokens"], 262152)
        self.assertEqual(body["reasoning_effort"], "xhigh")

    def test_control(self):
        body = self.send(True, True)
        self.assertEqual(body["temperature"], 0.65)
        self.assertNotIn("reasoning_budget_tokens", body)

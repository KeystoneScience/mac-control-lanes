import json
import unittest

if __package__:
    from ._support import CONTRACTS, FRAME_LIMIT, MCP_VERSION, fixture_mcp, frame, lanesctl, private_root, rpc
else:
    from _support import CONTRACTS, FRAME_LIMIT, MCP_VERSION, fixture_mcp, frame, lanesctl, private_root, rpc


DISPATCH_SENTINEL = "synthetic-provider-dispatch"


class ProtocolContractTests(unittest.TestCase):
    def test_wire_version_and_batch_ceiling_match_frozen_contract(self):
        source = CONTRACTS.read_text(encoding="utf-8")
        self.assertIn(f'public static let mcpProtocolVersion = "{MCP_VERSION}"', source)
        self.assertRegex(source, r"(?m)^\s*public static let maxBatchSteps = 8$")


class ProtocolFuzzTests(unittest.TestCase):
    def setUp(self):
        self.mcp = fixture_mcp(self, lanesctl(self), private_root(self), {
            "calls": {name: DISPATCH_SENTINEL for name in ("status", "observe", "manage", "act")},
        })
        self.mcp.initialize()

    def assert_rpc_error(self, message, codes, *, request_id=None):
        self.assertEqual(message["id"], request_id)
        self.assertIn(message.get("error", {}).get("code"), codes, message)

    def assert_call_rejected(self, request_id, name, arguments, *codes):
        response = self.mcp.ask(request_id, "tools/call", {"name": name, "arguments": arguments})
        self.assertNotIn(DISPATCH_SENTINEL, json.dumps(response))
        if "error" in response:
            self.assert_rpc_error(response, {-32602}, request_id=request_id)
            domain = response["error"].get("data", {}).get("code")
            if domain is not None:
                self.assertIn(domain, codes, response)
            return
        result = response["result"]
        self.assertIs(result.get("isError"), True, response)
        self.assertIn(result.get("structuredContent", {}).get("error"), codes, response)

    def assert_ping(self, request_id=100):
        self.assertEqual(self.mcp.ask(request_id, "ping").get("result"), {})

    def test_malformed_json_and_invalid_utf8_recover_on_next_line(self):
        for payload in (b'{"jsonrpc":?!}\n', b'{"invalid":"\xff"}\n', b'{"jsonrpc":"2.0",\n'):
            with self.subTest(payload=payload):
                self.mcp.send(payload)
                self.assert_rpc_error(self.mcp.receive(), {-32700})
                self.assert_ping()

    def test_truncated_frame_at_eof_cannot_dispatch(self):
        request = rpc(20, "tools/call", {"name": "status", "arguments": {}})
        self.mcp.send(frame(request)[:-2])
        self.mcp.process.stdin.close()
        response = self.mcp.receive(allow_eof=True)
        if response is not None:
            self.assert_rpc_error(response, {-32700, -32600})
            self.assertIsNone(self.mcp.receive(allow_eof=True))
        self.assertEqual(self.mcp.process.wait(timeout=5), 0, self.mcp.diagnostic())

    def test_complete_json_without_frame_delimiter_cannot_dispatch(self):
        request = rpc(20, "tools/call", {"name": "status", "arguments": {}})
        self.mcp.send(frame(request)[:-1])
        self.mcp.process.stdin.close()
        response = self.mcp.receive(allow_eof=True)
        if response is not None:
            self.assert_rpc_error(response, {-32700, -32600})
            self.assertIsNone(self.mcp.receive(allow_eof=True))
        self.assertEqual(self.mcp.process.wait(timeout=5), 0, self.mcp.diagnostic())

    def test_chunked_frame_is_not_truncated_until_eof(self):
        payload = frame(rpc(20, "ping"))
        self.mcp.send(payload[:9])
        self.mcp.send(payload[9:])
        self.assertEqual(self.mcp.receive(), {"jsonrpc": "2.0", "id": 20, "result": {}})

    def test_over_four_mib_frame_is_rejected_and_next_line_is_processed(self):
        request = rpc(20, "ping", {"padding": ""})
        overhead = len(frame(request)) - 1
        request["params"]["padding"] = "x" * (FRAME_LIMIT - overhead)
        self.assertEqual(self.mcp.ask(20, "ping", request["params"]).get("result"), {})
        request["params"]["padding"] += "x"
        request["id"] = 21
        payload = frame(request)
        self.assertEqual(len(payload) - 1, FRAME_LIMIT + 1)
        self.mcp.send(payload + frame(rpc(22, "ping")))
        self.assert_rpc_error(self.mcp.receive(), {-32700, -32600})
        self.assertEqual(self.mcp.receive(), {"jsonrpc": "2.0", "id": 22, "result": {}})

    def test_unknown_method_and_tool_are_distinct_refusals(self):
        self.assert_rpc_error(self.mcp.ask(20, "synthetic/unknown"), {-32601}, request_id=20)
        self.assert_call_rejected(21, "synthetic_unknown_tool", {}, "unknown_tool")
        self.assert_ping()

    def test_catalog_and_dispatch_both_enforce_closed_objects(self):
        tools = self.mcp.ask(20, "tools/list")["result"]["tools"]
        self.assertEqual({tool["name"] for tool in tools}, {
            "observe", "act", "manage", "status", "verify_state", "wait_for_user",
        })
        for tool in tools:
            with self.subTest(tool=tool["name"]):
                self.assertIs(tool["inputSchema"].get("additionalProperties"), False)
        for request_id, (name, args) in enumerate((
            ("status", {"unexpected": 1}),
            ("observe", {"window": "synthetic-window", "find": {"text": "fixture", "unexpected": 1}}),
            ("observe", {"window": "synthetic-window", "image": {"unexpected": True}}),
        ), start=21):
            with self.subTest(name=name, args=args):
                self.assert_call_rejected(request_id, name, args, "invalid_request")
        self.assert_dispatches(30, "status", {})

    def test_observe_and_app_launch_veto_foreground_aliases(self):
        for name, required in (
            ("observe", {"window": "synthetic-window"}),
            ("manage", {"op": "app.launch", "app": "invalid.example.SyntheticApp"}),
        ):
            for flag, value in (("foreground", True), ("background", False)):
                with self.subTest(tool=name, flag=flag):
                    self.assert_call_rejected(20, name, {**required, flag: value},
                                              "invalid_request", "foreground_disallowed")
            self.assert_dispatches(21, name, required)

    def test_act_rejects_invalid_operations_and_op_specific_fields(self):
        for steps in (
            [{"op": "unrecognized", "text": "x"}],
            [{"op": "type", "chord": "a", "text": "x"}],
            [{"op": "set_value", "ref": "synthetic-ref"}],
            [{"op": "click", "at": [1, 2], "count": 4}],
            [{"op": "type", "text": "valid"}, {"op": "press", "text": "not-a-chord"}],
        ):
            with self.subTest(steps=steps):
                self.assert_call_rejected(20, "act", {"receipt": "synthetic-receipt", "steps": steps},
                                          "invalid_request")
        self.assert_dispatches(21, "act", {"receipt": "synthetic-receipt", "steps": [{"op": "type", "text": "x"}]})

    def test_act_batch_boundary_eight_not_nine(self):
        step = {"op": "type", "text": "synthetic"}
        args = {"receipt": "synthetic-receipt", "steps": [step] * 9}
        self.assert_call_rejected(20, "act", args, "invalid_request")
        self.assert_call_rejected(21, "act", {**args, "steps": []}, "invalid_request")
        self.assert_dispatches(22, "act", {**args, "steps": [step] * 8})

    def assert_dispatches(self, request_id, tool, args):
        response = self.mcp.ask(request_id, "tools/call", {"name": tool, "arguments": args})
        self.assertIs(response.get("result", {}).get("isError"), False, response)
        self.assertIn(DISPATCH_SENTINEL, json.dumps(response["result"]))

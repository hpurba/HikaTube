#!/usr/bin/env python3
"""Exercise private-access conflicts and preservation without a network or VPN."""

from contextlib import redirect_stderr, redirect_stdout
from copy import deepcopy
import io
import unittest
from unittest.mock import patch

import setup_private_access as setup


HOST = "hikatube.example.ts.net"
OWN = {
    "TCP": {"443": {"HTTPS": True}},
    "Web": {HOST + ":443": {"Handlers": {"/": {"Proxy": setup.TARGET}}}},
}
OTHER = {
    "TCP": {"10000": {"TCPForward": "127.0.0.1:20000"}},
    "Services": {"svc:existing": {"TCP": {"443": {"HTTPS": True}}, "Tun": False}},
}
STATUS = {
    "BackendState": "Running", "TailscaleIPs": ["100.64.0.1"],
    "Self": {"DNSName": HOST + "."}, "CertDomains": [HOST],
    "AuthURL": "private authorization fixture must not appear in output",
}


class PrivateAccessTests(unittest.TestCase):
    def run_setup(self, initial, apply=False, concurrent=None, alter_other=False):
        state = deepcopy(initial)
        mutations = []
        reads = 0
        output = io.StringIO()

        def cli_json(cli, *args):
            nonlocal reads
            if args == ("status", "--json", "--peers=false"):
                return deepcopy(STATUS)
            self.assertEqual(args, ("serve", "status", "--json"))
            reads += 1
            if reads == 2 and concurrent is not None:
                for key, value in concurrent.items():
                    state.setdefault(key, {}).update(deepcopy(value))
            return deepcopy(state)

        def cli_run(cli, *args):
            self.assertEqual(args, setup.SERVE_ARGS)
            mutations.append(args)
            for key, value in OWN.items():
                state.setdefault(key, {}).update(deepcopy(value))
            if alter_other:
                state["Services"] = {}
            return "not printed"

        with patch.object(setup, "find_cli", return_value="fixture-cli"), \
             patch.object(setup, "cli_json", side_effect=cli_json), \
             patch.object(setup, "cli_run", side_effect=cli_run), \
             patch.object(setup, "health", return_value=True), \
             redirect_stdout(output), redirect_stderr(output):
            code = setup.main(["--apply"] if apply else [])
        self.assertNotIn(STATUS["AuthURL"], output.getvalue())
        return code, mutations, state, output.getvalue()

    def test_default_preflight_preserves_existing_services_without_mutation(self):
        code, mutations, state, output = self.run_setup(OTHER)
        self.assertEqual(code, 0, output)
        self.assertEqual(mutations, [])
        self.assertEqual(state, OTHER)
        self.assertIn("Read-only", output)

    def test_apply_adds_only_hikatube_and_preserves_other_ports_and_services(self):
        code, mutations, state, output = self.run_setup(OTHER, apply=True)
        self.assertEqual(code, 0, output)
        self.assertEqual(mutations, [setup.SERVE_ARGS])
        self.assertEqual(setup.unrelated_config(state, HOST), OTHER)
        self.assertTrue(setup.owns_route(state, HOST))

    def test_unrelated_443_and_funnel_routes_are_never_overwritten(self):
        conflicts = [
            {"TCP": {"443": {"TCPForward": "127.0.0.1:9999"}}},
            {"TCP": OWN["TCP"], "Web": {HOST + ":443": {"Handlers": {"/": {"Proxy": "http://private-fixture:9999"}}}}},
            {"TCP": OWN["TCP"], "Web": {"other.example.ts.net:443": OWN["Web"][HOST + ":443"]}},
            {"Foreground": {"session": OWN}},
            {"AllowFunnel": {"unrelated.example.ts.net:8443": True}},
            {"Foreground": {"session": {"AllowFunnel": {HOST + ":443": True}}}},
            {"Services": {"svc:existing": {"AllowFunnel": {HOST + ":443": True}}}},
        ]
        for config in conflicts:
            with self.subTest(config=config):
                code, mutations, state, output = self.run_setup(config, apply=True)
                self.assertEqual(code, 1, output)
                self.assertEqual(mutations, [])
                self.assertEqual(state, config)
                self.assertNotIn("private-fixture", output)

    def test_existing_owned_route_is_idempotent(self):
        initial = deepcopy(OTHER)
        for key, value in OWN.items():
            initial.setdefault(key, {}).update(deepcopy(value))
        code, mutations, state, output = self.run_setup(initial, apply=True)
        self.assertEqual(code, 0, output)
        self.assertEqual(mutations, [])
        self.assertEqual(state, initial)

    def test_concurrent_change_stops_before_mutation(self):
        code, mutations, state, output = self.run_setup(OTHER, apply=True, concurrent=OWN)
        self.assertEqual(code, 1)
        self.assertEqual(mutations, [])
        self.assertIn("changed during preflight", output)
        self.assertEqual(setup.unrelated_config(state, HOST), OTHER)

    def test_post_apply_detects_other_settings_loss_without_resetting(self):
        code, mutations, _, output = self.run_setup(OTHER, apply=True, alter_other=True)
        self.assertEqual(code, 1)
        self.assertEqual(mutations, [setup.SERVE_ARGS])
        self.assertIn("no reset or rollback", output)


if __name__ == "__main__":
    unittest.main(verbosity=2)

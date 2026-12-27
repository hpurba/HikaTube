#!/usr/bin/env python3
"""Test publication boundaries without publishing a service or using credentials."""

from contextlib import redirect_stderr, redirect_stdout
from copy import deepcopy
import io
import unittest
from unittest.mock import patch

import setup_public_access as setup
import test_private_access as fixtures


STATUS = dict(deepcopy(fixtures.STATUS), Self={
    "DNSName": fixtures.HOST + ".",
    "CapMap": {"https": [], "funnel": [], "https://tailscale.com/cap/funnel-ports?ports=443,8443,10000": []},
})


class PublicAccessTests(unittest.TestCase):
    def run_setup(self, initial, apply=False, ready=True, authenticated=True, concurrent=False):
        state = deepcopy(initial)
        mutations = []
        reads = 0
        output = io.StringIO()
        status = deepcopy(STATUS)
        if not ready:
            status["Self"]["CapMap"].pop("funnel")

        def cli_json(cli, *args):
            nonlocal reads
            if args == ("status", "--json", "--peers=false"):
                return deepcopy(status)
            self.assertEqual(args, ("serve", "status", "--json"))
            reads += 1
            if reads == 2 and concurrent:
                state.setdefault("TCP", {})["9999"] = {"TCPForward": "127.0.0.1:1234"}
            return deepcopy(state)

        def cli_run(cli, *args):
            self.assertEqual(args, setup.FUNNEL_ARGS)
            mutations.append(args)
            for key, value in fixtures.OWN.items():
                state.setdefault(key, {}).update(deepcopy(value))
            state.setdefault("AllowFunnel", {})[fixtures.HOST + ":443"] = True
            return "not printed"

        with patch.object(setup.private, "find_cli", return_value="fixture-cli"), \
             patch.object(setup.private, "cli_json", side_effect=cli_json), \
             patch.object(setup.private, "cli_run", side_effect=cli_run), \
             patch.object(setup.private, "health", return_value=True), \
             patch.object(setup, "auth_required", return_value=authenticated), \
             redirect_stdout(output), redirect_stderr(output):
            code = setup.main(["--apply"] if apply else [])
        self.assertNotIn(STATUS["AuthURL"], output.getvalue())
        return code, mutations, state, output.getvalue()

    def test_default_reports_missing_owner_enablement_without_mutation(self):
        code, mutations, state, output = self.run_setup(fixtures.OTHER, ready=False)
        self.assertEqual(code, 0, output)
        self.assertEqual(mutations, [])
        self.assertEqual(state, fixtures.OTHER)
        self.assertIn("owner enablement needed", output)

    def test_apply_adds_only_public_hikatube_and_preserves_other_services(self):
        for initial in (fixtures.OTHER, fixtures.OWN):
            with self.subTest(initial=initial):
                code, mutations, state, output = self.run_setup(initial, apply=True)
                self.assertEqual(code, 0, output)
                self.assertEqual(mutations, [setup.FUNNEL_ARGS])
                self.assertEqual(setup.route_state(state, fixtures.HOST), "public")
                self.assertEqual(
                    setup.private.unrelated_config(state, fixtures.HOST),
                    setup.private.unrelated_config(initial, fixtures.HOST),
                )

    def test_existing_public_hikatube_is_idempotent(self):
        initial = dict(deepcopy(fixtures.OWN), AllowFunnel={fixtures.HOST + ":443": True})
        code, mutations, state, output = self.run_setup(initial, apply=True)
        self.assertEqual(code, 0, output)
        self.assertEqual(mutations, [])
        self.assertEqual(state, initial)

    def test_conflicting_private_or_public_routes_are_not_changed(self):
        conflicts = [
            {"TCP": {"443": {"TCPForward": "127.0.0.1:9999"}}},
            {"AllowFunnel": {"other.example.ts.net:8443": True}},
            {"AllowFunnel": {fixtures.HOST + ":443": True}},
            {"Foreground": {"session": fixtures.OWN}},
            {"TCP": fixtures.OWN["TCP"], "Web": {fixtures.HOST + ":443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:9999"}}}}},
        ]
        for initial in conflicts:
            with self.subTest(initial=initial):
                code, mutations, state, output = self.run_setup(initial, apply=True)
                self.assertEqual(code, 1, output)
                self.assertEqual(mutations, [])
                self.assertEqual(state, initial)

    def test_missing_permission_or_backend_auth_blocks_publication(self):
        for kwargs in ({"ready": False}, {"authenticated": False}):
            with self.subTest(kwargs=kwargs):
                code, mutations, state, output = self.run_setup(fixtures.OTHER, apply=True, **kwargs)
                self.assertEqual(code, 1, output)
                self.assertEqual(mutations, [])
                self.assertEqual(state, fixtures.OTHER)

    def test_concurrent_configuration_change_blocks_publication(self):
        code, mutations, _, output = self.run_setup(fixtures.OTHER, apply=True, concurrent=True)
        self.assertEqual(code, 1)
        self.assertEqual(mutations, [])
        self.assertIn("changed during preflight", output)


if __name__ == "__main__":
    unittest.main(verbosity=2)

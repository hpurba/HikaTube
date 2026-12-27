#!/usr/bin/env python3
"""Offline source-contract checks; these do not compile or execute Android code."""
import ast
import re
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / "android/app/src/main/java/app/hikatube/hiketune"
ANDROID = "{http://schemas.android.com/apk/res/android}"


def routes():
    tree = ast.parse((ROOT / "backend/app/main.py").read_text())
    result = set()
    for node in ast.walk(tree):
        if not isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            continue
        for dec in node.decorator_list:
            if not isinstance(dec, ast.Call) or not isinstance(dec.func, ast.Attribute) or not dec.args:
                continue
            if dec.func.attr not in {"get", "post", "put", "delete", "patch"}:
                continue
            prefix = "/api/v1" if getattr(dec.func.value, "id", "") == "api" else ""
            result.add((dec.func.attr.upper(), prefix + ast.literal_eval(dec.args[0])))
    return result


class AndroidContractTest(unittest.TestCase):
    def test_every_literal_android_endpoint_exists_in_backend(self):
        def canonical(path):
            path = path.split("?")[0]
            path = re.sub(r"\$\{[^}]+\}", "{parameter}", path)
            return re.sub(r"\{[^}]+\}", "{parameter}", path)
        backend = {canonical(path) for _, path in routes()}
        source = (SOURCE / "BackendApi.kt").read_text()
        paths = re.findall(r'"(/(?:api/v1|healthz|readyz)[^"\n]*)"', source)
        self.assertGreaterEqual(len(paths), 15)
        for path in paths:
            # The request guard's prefix is not an endpoint.
            if path != "/api/v1/":
                self.assertIn(canonical(path), backend, path)

    def test_required_operations_match_real_backend_methods(self):
        expected = {
            ("GET", "/healthz"), ("GET", "/readyz"), ("GET", "/api/v1/config"),
            ("GET", "/api/v1/feed"), ("GET", "/api/v1/search"),
            ("GET", "/api/v1/queue"), ("POST", "/api/v1/queue"),
            ("PUT", "/api/v1/queue/order"), ("DELETE", "/api/v1/queue/{item_id}"),
            ("POST", "/api/v1/queue/{item_id}/retry"),
            ("POST", "/api/v1/queue/{item_id}/stream-url"),
            ("POST", "/api/v1/queue/{item_id}/playback"),
            ("GET", "/api/v1/queue/{item_id}/overview"),
            ("POST", "/api/v1/queue/{item_id}/overview"),
            ("GET", "/api/v1/videos/{video_id}/comments"),
        }
        self.assertTrue(expected.issubset(routes()))
        tree = ast.parse((ROOT / "backend/app/main.py").read_text())
        playback = next(n for n in ast.walk(tree) if isinstance(n, ast.ClassDef) and n.name == "PlaybackInput")
        fields = {n.target.id for n in playback.body if isinstance(n, ast.AnnAssign)}
        self.assertTrue({"event", "occurred_at"}.issubset(fields))
        api = (SOURCE / "BackendApi.kt").read_text()
        self.assertIn('.put("download_requested", true)', api)
        self.assertIn('.put("occurred_at",', api)
        self.assertIn('.put("ordered_ids",', api)

    def test_launch_resources_and_2d_security_boundaries(self):
        manifest = ET.parse(ROOT / "android/app/src/main/AndroidManifest.xml").getroot()
        app = manifest.find("application")
        self.assertEqual("HikaTube", app.get(ANDROID + "label"))
        self.assertEqual("false", app.get(ANDROID + "allowBackup"))
        activity = app.find("activity")
        self.assertEqual("true", activity.get(ANDROID + "resizeableActivity"))
        self.assertEqual("true", activity.get(ANDROID + "supportsPictureInPicture"))
        self.assertTrue((SOURCE / (activity.get(ANDROID + "name").strip(".") + ".kt")).is_file())
        for xml in (ROOT / "android/app/src/main/res").rglob("*.xml"):
            ET.parse(xml)
        self.assertEqual("false", manifest.find("uses-feature").get(ANDROID + "required"))
        self.assertEqual({
            "android.permission.INTERNET", "android.permission.ACCESS_NETWORK_STATE", "android.permission.WAKE_LOCK",
            "android.permission.FOREGROUND_SERVICE", "android.permission.FOREGROUND_SERVICE_MEDIA_PLAYBACK",
        }, {p.get(ANDROID + "name") for p in manifest.findall("uses-permission")})
        service = app.find("service")
        self.assertEqual("mediaPlayback", service.get(ANDROID + "foregroundServiceType"))
        self.assertEqual("false", service.get(ANDROID + "exported"))
        media = (SOURCE / "Playback.kt").read_text()
        self.assertNotIn('setRequestProperty("Authorization"', media)
        settings = (SOURCE / "Connection.kt").read_text()
        self.assertIn('"AES/GCM/NoPadding"', settings)
        self.assertIn("context.noBackupFilesDir", settings)
        self.assertTrue((ROOT / ".github/workflows/android.yml").is_file())


if __name__ == "__main__":
    unittest.main(verbosity=2)

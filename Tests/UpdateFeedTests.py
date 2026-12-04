# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Vorssaint

import copy
import importlib.util
import json
import pathlib
import unittest

root = pathlib.Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("publish_update_feed", root / "Tools/publish-update-feed.py")
publisher = importlib.util.module_from_spec(spec)
spec.loader.exec_module(publisher)


class UpdateFeedTests(unittest.TestCase):
    repository = "example/app"

    def release(self):
        return {"tag_name": "v3.5.0+build.123", "draft": False, "prerelease": False,
                "body": "Update notes", "assets": [
                    {"name": name, "size": 100,
                     "browser_download_url": f"https://github.com/{self.repository}/releases/download/v3.5.0/{name}",
                     "digest": "sha256:" + "a" * 64}
                    for name in ["Vorssaint.dmg", "Vorssaint-Developer.dmg"]]}

    def test_complete_release_retains_identity_digest_and_notes(self):
        release = self.release()
        self.assertEqual(publisher.build_feed([release], self.repository), [release])

    def test_partial_or_unverified_release_is_not_offered(self):
        for variant in ["draft", "partial", "wrong_repository", "bad_digest", "oversize"]:
            with self.subTest(variant=variant):
                release = self.release()
                if variant == "draft":
                    release["draft"] = True
                elif variant == "partial":
                    release["assets"].pop()
                elif variant == "wrong_repository":
                    release["assets"][0]["browser_download_url"] = "https://github.com/attacker/app/releases/download/v1/app.dmg"
                elif variant == "bad_digest":
                    release["assets"][0]["digest"] = None
                else:
                    release["assets"][0]["size"] = 201 * 1024 * 1024
                self.assertEqual(publisher.build_feed([release], self.repository), [])

    def test_new_feed_uses_an_independent_branch(self):
        calls = []
        original = publisher.api

        def api(path, method="GET", body=None, missing_ok=False):
            calls.append((path, method, copy.deepcopy(body)))
            if path.endswith("releases?per_page=20"):
                return [self.release()]
            if path.endswith("git/ref/heads/updates"):
                return None
            if path.endswith("git/trees"):
                return {"sha": "tree"}
            if path.endswith("git/commits"):
                return {"sha": "commit"}
            return None

        try:
            publisher.api = api
            publisher.publish(self.repository)
        finally:
            publisher.api = original
        tree = next(body for path, _, body in calls if path.endswith("git/trees"))
        self.assertEqual(tree["tree"][0]["path"], "releases.json")
        self.assertEqual(json.loads(tree["tree"][0]["content"])[0]["tag_name"], self.release()["tag_name"])
        commit = next(body for path, _, body in calls if path.endswith("git/commits"))
        self.assertEqual(commit["parents"], [])
        self.assertEqual(calls[-1][2], {"ref": "refs/heads/updates", "sha": "commit"})

    def test_release_job_cannot_report_success_without_its_verified_assets(self):
        original = publisher.api
        calls = []
        try:
            def api(path, **kwargs):
                calls.append(path)
                return []
            publisher.api = api
            with self.assertRaises(RuntimeError):
                publisher.publish(self.repository, required_tag="v3.5.0+build.123")
        finally:
            publisher.api = original
        self.assertEqual(calls, [f"repos/{self.repository}/releases?per_page=20"])


if __name__ == "__main__":
    unittest.main()

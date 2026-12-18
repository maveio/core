import unittest
from unittest.mock import patch

import review
from policy import API, ENCODING, MANIFEST


SHA = "a" * 40
PR = dict(state="open", base=dict(ref="main", sha="b" * 40), head=dict(sha=SHA))
USER = dict(type="User", id=42)
COMMENT = dict(action="created", sender=USER, issue=dict(number=7, pull_request={}),
               comment=dict(user=USER, body="/confirm-sensitive " + SHA))


class Detection(unittest.TestCase):
    def test_paths(self):
        cases = {
            "priv/repo/migrations/001_example.exs": "Migrations",
            ".github/workflows/replacement.yml": "Review automation",
            ".github/sensitive-review/policy.py": "Review automation",
            "priv/clickhouse_repo/migrations/002_example.exs": "Migrations",
            "lib/mave_core/public_api.ex": API,
            "lib/mave_core_web/controllers/api/videos_controller.ex": API,
            "lib/mave_core/analytics/video.ex": API,
            "lib/mave_core/embeds/settings_serializer.ex": MANIFEST,
            "lib/mave_core/embeds/manifest_publisher.ex": MANIFEST,
            "lib/mave_core/flow/manifest_builder.ex": MANIFEST,
            "lib/mave_core/assets/rendition.ex": ENCODING,
            "lib/mave_core/media/rendition_sizing.ex": ENCODING,
            "lib/mave_core/flow/steps/media_build_hls_master_step.ex": ENCODING,
            "deploy/encoding-booster/encoder/main.go": ENCODING,
        }
        for path, group in cases.items():
            with self.subTest(path=path):
                self.assertIn(group, review.classify(path))

    def test_ordinary_change(self):
        for path in ["README.md", "assets/css/app.css", "lib/dashboard/home.ex"]:
            self.assertFalse(review.classify(path, "def title, do: 'Hello'"))
        self.assertEqual("success", review.report(7, SHA, {})["conclusion"])

    def test_indirect_signals(self):
        self.assertIn(API, review.classify("lib/helper.ex", "json(conn, data)"))
        self.assertIn(MANIFEST, review.classify("lib/helper.ex", "SettingsSerializer.manifest_settings()"))
        self.assertIn(ENCODING, review.classify("lib/helper.ex", "ffmpeg -i input.mp4"))

    def test_rename_out_and_removed_signal(self):
        paths = b"priv/repo/migrations/old.exs\0lib/new.ex\0"
        with patch.object(review, "git", side_effect=[b"base\n", paths, b"", b"-ffmpeg\n"]) as git:
            groups = review.inspect("base", SHA)
        self.assertIn("--no-renames", git.call_args_list[1].args)
        self.assertIn("Migrations", groups)
        self.assertIn(ENCODING, groups)

    def test_single_summary_and_untrusted_filename(self):
        path = "line\n```<img>\u202e"
        body = review.report(7, SHA, {API: [path], MANIFEST: ["file"]})
        self.assertEqual("action_required", body["conclusion"])
        self.assertEqual(1, len(body["actions"]))
        self.assertIn(API, body["output"]["summary"])
        self.assertIn(MANIFEST, body["output"]["summary"])
        self.assertNotIn(path, body["output"]["summary"])
        self.assertEqual("failure", review.report(7, SHA, {API: ["x"] * 17000})["conclusion"])


class Confirmation(unittest.TestCase):
    pending = dict(id=45, conclusion="action_required")

    def test_button_is_bound_to_sender_and_existing_run(self):
        event = dict(sender=USER, action="requested_action", check_run=dict(id=45),
                     requested_action=dict(identifier=review.ACTION))
        for reviewer, check, expected in [("42", self.pending, True), ("9", self.pending, False),
                                          ("42", dict(self.pending, id=1), False), ("42", None, False)]:
            self.assertEqual(expected, review.confirmation("check_run", event, reviewer, 7, SHA, check))

    def test_exact_fresh_comment_only(self):
        for event, sha, expected in [(COMMENT, SHA, True), (COMMENT, "c" * 40, False),
                                     (dict(COMMENT, action="edited"), SHA, False),
                                     (dict(COMMENT, sender=dict(USER, id=0)), SHA, False),
                                     (dict(COMMENT, sender=dict(USER, type="Bot")), SHA, False)]:
            self.assertEqual(expected, review.confirmation("issue_comment", event, "42", 7, sha, self.pending))

    def test_stacked_pr_waits_for_main(self):
        self.assertIsNone(review.revision(dict(PR, base=dict(ref="feature"))))
        self.assertEqual(("b" * 40, SHA), review.revision(PR))

    def test_same_name_from_wrong_app_ignored(self):
        with patch.object(review, "pages", return_value=[dict(name=review.NAME, app=dict(id=20))]):
            self.assertIsNone(review.existing(SHA, "10"))

    @patch.dict("os.environ", READ_TOKEN="fixture")
    @patch("review.subprocess.run")
    @patch("review.git", return_value=SHA.encode())
    @patch("review.inspect", return_value={"Migrations": ["example"]})
    @patch("review.existing")
    @patch("review.api")
    def test_fresh_inspection_required(self, api, existing, inspect, git, run):
        api.return_value = PR
        existing.return_value = None
        review.review(7, "workflow_run", {}, "10", "42")
        body = api.call_args.args[1]
        self.assertEqual("action_required", body["conclusion"])
        existing.return_value = dict(self.pending, external_id=body["external_id"])
        review.review(7, "issue_comment", COMMENT, "10", "42")
        self.assertEqual("success", api.call_args.args[1]["conclusion"])
        inspect.return_value = {"Migrations": ["different"]}
        review.review(7, "issue_comment", COMMENT, "10", "42")
        self.assertEqual(("pulls/7",), api.call_args.args)
        git.return_value = b"stale"
        with self.assertRaises(ValueError):
            review.review(7, "workflow_run", {}, "10", "42")


if __name__ == "__main__":
    unittest.main()

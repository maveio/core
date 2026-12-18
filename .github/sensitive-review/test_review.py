import unittest
from unittest.mock import patch

import conversation
import review
from policy import API, ENCODING, MANIFEST


SHA = "a" * 40
PR = dict(state="open", base=dict(ref="main", sha="b" * 40), head=dict(sha=SHA))
BOT = dict(type="Bot", id=41898282, login="github-actions[bot]")
USER = dict(type="User", id=42, login="reviewer")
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
        self.assertEqual("success", review.report(7, SHA, "")["conclusion"])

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
        body = review.report(7, SHA, conversation.files_by_category({API: [path], MANIFEST: ["file"]}))
        self.assertEqual("action_required", body["conclusion"])
        self.assertEqual(0, len(body["actions"]))
        self.assertIn(API, body["output"]["summary"])
        self.assertIn(MANIFEST, body["output"]["summary"])
        self.assertNotIn(path, body["output"]["summary"])
        self.assertEqual("failure", review.report(7, SHA, "x" * 64000)["conclusion"])


class ReviewFlow(unittest.TestCase):
    def setUp(self):
        self.pr = PR
        self.groups = {"Migrations": ["example.exs"]}
        self.checks = {}
        self.comments = {}
        self.writes = []
        self.updates = []
        self.attempt = patch.dict("os.environ", GITHUB_RUN_ATTEMPT="1")
        self.attempt.start()
        self.addCleanup(self.attempt.stop)
        for name, fn in (("api", self.api), ("inspect_revision", lambda *_: self.groups)):
            mock = patch.object(review, name, side_effect=fn)
            mock.start()
            self.addCleanup(mock.stop)

    def api(self, path, body=None, method="GET", *, workflow=False):
        if body is not None:
            self.writes.append((path, method))
        if path == "pulls/7":
            return self.pr
        if path.startswith("commits/"):
            return {"check_runs": [c for c in self.checks.values() if c["head_sha"] in path]}
        if path.startswith("check-runs"):
            self.assertFalse(workflow)
            if method == "POST":
                cid = 100 + len(self.checks)
                self.checks[cid] = dict(body, id=cid, app={"id": 10})
            else:
                cid = int(path.split("/")[-1])
                self.checks[cid] = dict(self.checks[cid], **(body or {}))
            return self.checks[cid]
        self.assertTrue(workflow)
        if path.startswith("issues/7/comments?"):
            return list(self.comments.values())
        if path == "issues/7/comments" and method == "POST":
            cid = 501 + len(self.comments)
            self.comments[cid] = dict(id=cid, user=BOT, updated_at="first", **body)
        elif path.startswith("issues/comments/"):
            cid = int(path.split("/")[-1])
            if body:
                self.updates.append((body["body"], self.checks[100]["conclusion"]))
            self.comments[cid] = dict(self.comments[cid], **(body or {}))
        else:
            self.fail(path)
        return self.comments[cid]

    def run_event(self, event=None):
        review.review(7, "issue_comment" if event else "workflow_dispatch", event or {}, "10", "42")

    def tick(self, sender=USER, cid=501):
        item = self.comments[cid]
        self.comments[cid] = dict(item, updated_at="later", body=item["body"].replace("- [ ]", "- [x]"))
        return dict(COMMENT, sender=sender, action="edited", comment=self.comments[cid],
                    changes={"body": {"from": item["body"]}})

    def pending(self):
        self.assertEqual(self.checks[100]["conclusion"], "action_required")
        self.assertIn("- [ ] I confirm", self.comments[501]["body"])

    def test_create_confirm_refresh_and_new_head(self):
        self.run_event()
        self.pending()
        self.assertEqual([], self.checks[100]["actions"])
        self.assertIn("Conversation", self.checks[100]["output"]["title"])
        self.run_event(self.tick())
        self.assertEqual("success", self.checks[100]["conclusion"])
        self.assertIn("Confirmed by", self.comments[501]["body"])
        self.writes.clear()
        self.run_event()
        self.assertEqual([], self.writes)
        self.pr = dict(PR, head=dict(sha="c" * 40))
        self.run_event()
        self.assertEqual("action_required", self.checks[101]["conclusion"])
        self.assertEqual([501], list(self.comments))
        self.assertIn("c" * 40, self.comments[501]["body"])
        self.assertIn("- [ ]", self.comments[501]["body"])

    def test_progress_and_reviewer_for_current_and_original_prompt(self):
        for legacy in (False, True):
            with self.subTest(legacy=legacy):
                self.run_event()
                body = self.comments[501]["body"]
                self.assertIn("seconds", body)
                if legacy:
                    self.comments[501]["body"] = body.replace(
                        conversation.WAIT, "Wait for the check to turn green.")
                self.run_event(self.tick())
                self.assertIn("Processing confirmation…", self.updates[-2][0])
                self.assertEqual("action_required", self.updates[-2][1])
                self.assertIn("Confirmed by @reviewer", self.updates[-1][0])
                self.assertEqual("success", self.updates[-1][1])
                self.checks.clear()
                self.comments.clear()

    def test_failed_check_write_restores_prompt_and_allows_fresh_click(self):
        self.run_event()
        event = self.tick()
        with patch.object(review, "save_check", side_effect=RuntimeError):
            with self.assertRaises(RuntimeError):
                self.run_event(event)
        self.pending()
        self.run_event(event)
        self.pending()
        self.run_event(self.tick())
        self.assertEqual("success", self.checks[100]["conclusion"])

    def test_lost_response_after_success_recovers_the_confirmed_comment(self):
        for endpoint in ("check-runs/100", "issues/comments/501"):
            self.run_event()

            def lost_response(path, body=None, *args, **kwargs):
                result = self.api(path, body, *args, **kwargs)
                if (path == endpoint and body and self.checks[100]["conclusion"] == "success"
                        and not lost_response.failed):
                    lost_response.failed = True
                    raise RuntimeError("Lost response")
                return result

            lost_response.failed = False
            with patch.object(review, "api", side_effect=lost_response):
                self.run_event(self.tick())
            self.assertTrue(lost_response.failed)
            self.assertIn("Confirmed by @reviewer", self.comments[501]["body"])
            self.checks.clear()
            self.comments.clear()

    def test_head_or_comment_change_while_processing_fails_closed(self):
        self.run_event()
        for change in ("head", "comment"):
            def race(*args, **kwargs):
                result = self.api(*args, **kwargs)
                if len(args) == 3 and "Processing confirmation…" in args[1].get("body", ""):
                    if change == "head":
                        self.pr = dict(PR, head=dict(sha="c" * 40))
                    else:
                        self.comments[501] = dict(result, body="edited")
                return result

            with patch.object(review, "api", side_effect=race), self.assertRaises(ValueError):
                self.run_event(self.tick())
            self.assertEqual("action_required", self.checks[100]["conclusion"])
            self.pr = PR
            self.run_event()
            self.pending()

    def test_plain_pr_creates_no_comment_and_retires_old_prompt(self):
        self.groups = {}
        self.run_event()
        self.assertEqual("success", self.checks[100]["conclusion"])
        self.assertEqual({}, self.comments)
        self.groups = {API: ["file"]}
        self.run_event()
        self.pending()
        self.groups = {}
        self.run_event()
        self.assertIn("No sensitive changes", self.comments[501]["body"])

    def test_old_check_and_changed_scope(self):
        self.run_event()
        old = self.tick()
        self.groups = {API: ["file"]}
        self.run_event(old)
        self.assertEqual("action_required", self.checks[100]["conclusion"])
        self.run_event()
        self.run_event(old)
        self.pending()
        self.pr = dict(PR, head=dict(sha="c" * 40))
        self.run_event()
        self.run_event(old)
        self.assertEqual("action_required", self.checks[101]["conclusion"])

    def test_manual_edit_other_user_replay_and_rerun(self):
        self.run_event()
        self.run_event(self.tick(dict(USER, id=55)))
        self.assertFalse(any("Processing" in body for body, _ in self.updates))
        self.pending()
        event = self.tick()
        self.comments[501] = dict(event["comment"], body=event["comment"]["body"] + " extra")
        self.run_event(dict(event, comment=self.comments[501]))
        self.pending()
        self.run_event(event)
        self.pending()
        with patch.dict("os.environ", GITHUB_RUN_ATTEMPT="2"):
            self.run_event(self.tick())
        self.pending()

    def test_forged_comment_wrong_id_and_missing_before(self):
        self.run_event()
        for author in [USER, BOT]:
            self.comments[999] = dict(self.comments[501], id=999, user=author)
            self.run_event(self.tick(cid=999))
            self.pending()
        self.run_event(dict(self.tick(), changes={}))
        self.pending()

    def test_missing_comment_and_failed_binding_recover_without_approval(self):
        self.run_event()
        self.checks[100]["external_id"] = self.checks[100]["external_id"].replace(":501:", ":0:")
        self.run_event()
        self.assertEqual([501], list(self.comments))
        self.comments.clear()
        self.run_event()
        self.pending()

    def test_existing_unlinked_check_backfill_and_exact_command(self):
        self.run_event()
        legacy = self.checks[100]
        legacy["external_id"] = legacy["external_id"].rsplit(":", 2)[0]
        self.comments.clear()
        self.run_event()
        self.pending()
        for text in ["/confirm-sensitive " + "c" * 40, "/confirm-sensitive " + SHA + " extra",
                     "/confirm-sensitive " + SHA]:
            cmd = dict(COMMENT["comment"], body=text, id=902, updated_at="now")
            self.comments[902] = cmd
            self.run_event(dict(COMMENT, comment=cmd))
            if text == COMMENT["comment"]["body"]:
                self.assertIn("Processing confirmation…", self.updates[-2][0])
                self.assertEqual("success", self.checks[100]["conclusion"])
            else:
                self.pending()

    def test_command_still_works_if_the_prompt_was_deleted(self):
        self.run_event()
        self.comments.clear()
        cmd = dict(COMMENT["comment"], id=902, updated_at="now")
        self.comments[902] = cmd
        self.run_event(dict(COMMENT, comment=cmd))
        self.assertEqual("success", self.checks[100]["conclusion"])
        self.assertIn("Confirmed by", self.comments[502]["body"])

    def test_backfill_preserves_legacy_success(self):
        self.run_event()
        check = self.checks[100]
        check.update(conclusion="success", external_id=check["external_id"].rsplit(":", 2)[0])
        self.comments.clear()
        self.writes.clear()
        self.run_event()
        self.assertEqual([], self.writes)

    def test_only_exact_transition_on_live_comment(self):
        self.run_event()
        event = self.tick()
        expected = event["changes"]["body"]["from"]
        for invalid in [dict(event, issue=dict(number=8, pull_request={})),
                        dict(event, sender=dict(USER, type="Bot")),
                        dict(event, changes={"body": {"from": "other"}}),
                        dict(event, comment=dict(event["comment"], user=USER)),
                        dict(event, comment=dict(event["comment"], updated_at="old"))]:
            self.assertFalse(conversation.confirmed(invalid, "42", 7, SHA, expected, self.comments[501], "1"))

    def test_refresh_never_confirms_an_existing_tick(self):
        self.run_event()
        self.tick()
        self.run_event()
        self.pending()

    def test_replay_after_head_change_and_foreign_action(self):
        self.run_event()
        old = self.tick()
        self.pr = dict(PR, head=dict(sha="c" * 40))
        self.run_event()
        self.run_event(old)
        self.assertEqual("action_required", self.checks[101]["conclusion"])
        self.assertIn("- [ ]", self.comments[501]["body"])

    def test_large_review_cannot_be_approved(self):
        self.groups = {API: ["x" * 512] * 130}
        self.run_event()
        self.assertEqual("failure", self.checks[100]["conclusion"])
        self.assertNotIn("- [ ]", self.comments[501]["body"])

    def test_event_selection_and_schedule_repair(self):
        pr = dict(PR, number=7)
        with patch.object(review, "pages", return_value=[pr]), patch.object(review, "existing") as check:
            check.return_value = None
            self.assertEqual([7], review.targets("schedule", {}, "10"))
            check.return_value = dict(external_id=f"7:{SHA}:" + "d" * 64, conclusion="action_required")
            self.assertEqual([7], review.targets("schedule", {}, "10"))
            check.return_value["external_id"] += ":501:" + "e" * 24
            self.assertEqual([], review.targets("schedule", {}, "10"))
            self.assertEqual([7], review.targets("workflow_dispatch", dict(inputs={}), "10"))
            self.assertEqual([], review.targets("workflow_run", dict(workflow_run=dict(head_sha="other")), "10"))

    def test_changed_revision_during_inspection_stops_writes(self):
        with patch.object(review, "revision", side_effect=[("b" * 40, SHA), ("c" * 40, SHA)]):
            with self.assertRaises(ValueError):
                self.run_event()
        self.assertEqual([], self.writes)

    def test_stacked_pr_waits_for_main(self):
        self.pr = dict(PR, base=dict(ref="feature"))
        self.run_event()
        self.assertEqual([], self.writes)

    def test_same_name_from_wrong_app_ignored(self):
        with patch.object(review, "pages", return_value=[dict(name=review.NAME, app=dict(id=20))]):
            self.assertIsNone(review.existing(SHA, "10"))


if __name__ == "__main__":
    unittest.main()

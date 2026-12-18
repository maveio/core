"""Run from trusted main only. Never check out a pull request or consume CI artifacts."""
import hashlib
import json
import os
import re
import secrets
import subprocess
import sys
from pathlib import Path

import conversation
from policy import PATHS, SIGNALS

NAME = "Sensitive changes"
PROTECTED = re.compile(r"^\.github/(workflows/|sensitive-review/|actions/)")


def git(*args):
    return subprocess.check_output(["git", *args])


def classify(path, lines=""):
    groups = {name for name, pattern in PATHS.items() if re.search(pattern, path, re.I)}
    if PROTECTED.match(path) or path in (".github", ".github/sensitive-review", ".github/workflows"):
        groups.add("Review automation")
    for name, pattern in SIGNALS.items():
        if re.search(pattern, lines, re.I):
            groups.add(name)
    return groups


def inspect(base, head):
    # Disable renames so both sides are examined, including moves out of scope.
    bases = git("merge-base", "--all", base, head).splitlines()
    if len(bases) != 1:
        raise ValueError("Ambiguous merge base")
    start = bases[0].decode()
    diff = ["diff", "--no-renames", "--no-ext-diff", "--no-textconv"]
    paths = git(*diff, "--name-only", "-z", start, head).split(b"\0")[:-1]
    matches = {}
    for raw in paths:
        path = os.fsdecode(raw)
        lines = ""
        if (path.endswith((".ex", ".exs", ".heex", ".eex", ".js", ".ts", ".go", ".sh", ".py"))
                and path.startswith(("lib/", "assets/js/", "config/", "deploy/", "priv/", "scripts/"))):
            patch = git("--literal-pathspecs", *diff, "--text", "-U0", start, head, "--", path)
            lines = "\n".join(line[1:].decode(errors="replace") for line in patch.splitlines()
                              if line.startswith((b"+", b"-")))
        for group in classify(path, lines):
            matches.setdefault(group, []).append(path)
    return matches


def api(path, body=None, method="GET", *, workflow=False):
    args = ["gh", "api", "repos/" + os.environ["GITHUB_REPOSITORY"] + "/" + path]
    if body is not None:
        args += ["-X", method, "--input", "-"]
    env = {**os.environ, "GH_TOKEN": os.environ["WORKFLOW_TOKEN"]} if workflow else None
    result = subprocess.check_output(args, input=json.dumps(body).encode() if body else None, env=env)
    return json.loads(result)


def pages(path, key=None, *, workflow=False):
    for page in range(1, 1001):
        data = api(f"{path}&per_page=100&page={page}", workflow=workflow)
        rows = data[key] if key else data
        yield from rows
        if len(rows) < 100:
            return
    raise ValueError("Incomplete pagination")


def existing(sha, app):
    checks = pages(f"commits/{sha}/check-runs?app_id={app}&filter=latest", "check_runs")
    return next((c for c in checks if str(c["app"]["id"]) == app and c["name"] == NAME and c["head_sha"] == sha), None)


def revision(pr):
    if pr["state"] == "open" and pr["base"]["ref"] == "main":
        return pr["base"]["sha"], pr["head"]["sha"]


def report(number, sha, files, approved=False):
    title = "No sensitive changes detected"
    state = "success"
    summary = f"PR #{number} · `{sha}`"
    if files:
        title = "Confirmed by designated reviewer" if approved else "Confirm in the PR Conversation tab"
        if not approved:
            state = "action_required"
            summary += ("\n\nReview the diff, then tick the box in the Sensitive changes comment "
                        "or post this exact comment on the PR:\n\n"
                        f"`/confirm-sensitive {sha}`")
        summary += "\n\n" + files
    if len(files.encode()) > conversation.LIMIT:
        title, state = "Split this PR to review all files", "failure"
        summary = "Too many matches to display safely. No approval accepted."
    return dict(status="completed", conclusion=state, actions=[], output=dict(title=title, summary=summary))


def binding(check):
    if check:
        match = re.fullmatch(r"(\d+:[a-f0-9]{40}:[a-f0-9]{64}):(\d+):([a-f0-9]{24})", check["external_id"] or "")
        if match:
            return match[1], int(match[2]), match[3]
    return None, 0, None


def find_comment(number, app, comments, bound_id):
    # A marker alone is forgeable, even by another workflow using the same bot.
    # Require the dedicated App's previous check to point back to this comment.
    if bound_id in comments:
        return comments[bound_id]
    for comment in reversed(list(comments.values())):
        marker = conversation.MARKER.match(comment["body"])
        if not marker:
            continue
        prior = api(f"check-runs/{marker[1]}")
        identity, linked, nonce = binding(prior)
        if (str(prior["app"]["id"]) == app and prior["name"] == NAME and identity
                and identity.startswith(f"{number}:") and nonce == marker[2]
                and linked in (0, comment["id"])):
            return comment


def save_check(check, head, result, external_id):
    body = dict(result, external_id=external_id)
    if not check:
        return api("check-runs", dict(body, head_sha=head, name=NAME), "POST")
    if (check["external_id"] == external_id and check["conclusion"] == body["conclusion"]
            and check["output"]["title"] == body["output"]["title"]):
        return check
    return api(f"check-runs/{check['id']}", body, "PATCH")


def inspect_revision(number, base, head):
    # Fetch objects only. Never check out a PR or use a contributor's artifacts.
    subprocess.run(["git", "-c", "credential.helper=!gh auth git-credential", "fetch",
                    "--no-tags", "--no-recurse-submodules", "origin", f"refs/pull/{number}/head"],
                   env={**os.environ, "GH_TOKEN": os.environ["WORKFLOW_TOKEN"]}, check=True)
    if git("rev-parse", "FETCH_HEAD").decode().strip() != head:
        raise ValueError("Head changed during fetch")
    return inspect(base, head)


def finish_confirmation(number, current, check, comment, nonce, files, payload):
    """Keep the App check blocked until the last revision and comment checks pass."""
    head = current[1]
    path = f"issues/comments/{comment['id']}"
    args = number, head, check["id"], nonce, files
    login = payload["sender"]["login"]
    result = report(number, head, files, True)
    if result["conclusion"] != "success":
        raise ValueError("Invalid review scope")
    result["output"]["title"] = f"Confirmed by @{login}"
    progress = conversation.render(*args, "processing")
    final = conversation.render(*args, "success", login)
    try:
        api(path, {"body": progress}, "PATCH", workflow=True)
        if api(path, workflow=True)["body"] != progress:
            raise ValueError("Review comment changed")
        if payload["action"] == "created":
            cmd = payload["comment"]
            live = api(f"issues/comments/{cmd['id']}", workflow=True)
            if (live["body"], live["updated_at"]) != (cmd["body"], cmd["updated_at"]):
                raise ValueError("Confirmation command changed")
        if revision(api(f"pulls/{number}")) != current:
            raise ValueError("PR changed during confirmation")
        save_check(check, head, result, check["external_id"])
        api(path, {"body": final}, "PATCH", workflow=True)
    except Exception:
        # A failed request may already have reached GitHub. Recover the display
        # from the App's decision without ever retrying an approval.
        latest = api(f"check-runs/{check['id']}")
        if latest["external_id"] != check["external_id"]:
            raise
        body = api(path, workflow=True)["body"]
        if latest["conclusion"] == "success":
            if body != final:
                api(path, {"body": final}, "PATCH", workflow=True)
            return
        if body == progress or body == comment["body"]:
            api(path, {"body": conversation.render(*args, "action_required")}, "PATCH", workflow=True)
        raise


def review(number, event, payload, app, reviewer):
    endpoint = f"pulls/{number}"
    current = revision(api(endpoint))
    if not current:
        return
    base, head = current
    check = existing(head, app)
    previous, bound_id, nonce = binding(check)
    groups = inspect_revision(number, base, head)
    digest = hashlib.sha256(json.dumps(groups, sort_keys=True).encode()).hexdigest()
    identity = f"{number}:{head}:{digest}"
    files = conversation.files_by_category(groups)
    same = check and identity in (previous, check["external_id"])
    approved = bool(same and check["conclusion"] == "success")
    if event == "issue_comment" and payload["action"] == "edited" and bound_id:
        comment = api(f"issues/comments/{bound_id}", workflow=True)
        if not conversation.is_bot(comment) or comment["id"] != bound_id:
            return
    else:
        comments = {c["id"]: c for c in pages(f"issues/{number}/comments?sort=created", workflow=True)
                    if conversation.is_bot(c)}
        comment = find_comment(number, app, comments, bound_id)
    if event == "issue_comment":
        if not same or check["conclusion"] != "action_required" or not groups:
            return
        expected = None
        if payload["action"] == "edited":
            if not bound_id or payload["comment"]["id"] != bound_id:
                return
            expected = conversation.render(number, head, check["id"], nonce, files, "action_required")
            live = comment
        else:
            live = api(f"issues/comments/{payload['comment']['id']}", workflow=True)
        approved = conversation.confirmed(payload, reviewer, number, head, expected, live,
                                           os.environ["GITHUB_RUN_ATTEMPT"])
        if approved and bound_id and comment and comment["id"] == bound_id:
            return finish_confirmation(number, current, check, comment, nonce, files, payload)
        if not approved and not expected:
            return

    if revision(api(endpoint)) != current:
        raise ValueError("PR changed during inspection")
    result = report(number, head, files, approved)
    login = None
    if approved and groups and check["conclusion"] == "success":
        match = re.fullmatch(r"Confirmed by @([\w-]+)", check["output"]["title"])
        if match:
            login = match[1]
            result["output"]["title"] = check["output"]["title"]
    if not groups and not comment:
        save_check(check, head, result, identity)
        return
    if approved and not comment and same and check["conclusion"] == "success":
        return  # Do not solicit confirmation again on a previously approved head.

    linked = comment["id"] if comment else 0
    if not same or not nonce or bound_id != linked:
        nonce = secrets.token_hex(12)
    # Anchor the identity before posting. A lost POST response is recoverable on refresh.
    check = save_check(check, head, result, f"{identity}:{linked}:{nonce}")
    body = conversation.render(number, head, check["id"], nonce, files, result["conclusion"], login)
    if not comment:
        posted = api(f"issues/{number}/comments", {"body": body}, "POST", workflow=True)
        if not conversation.is_bot(posted) or posted["body"] != body:
            raise ValueError("Unexpected comment author or content")
        save_check(check, head, result, f"{identity}:{posted['id']}:{nonce}")
    elif comment["body"] != body:
        api(f"issues/comments/{linked}", {"body": body}, "PATCH", workflow=True)


def targets(event, payload, app):
    if event == "workflow_dispatch" and payload["inputs"].get("number"):
        return [int(payload["inputs"]["number"])]
    sha = payload["workflow_run"]["head_sha"] if event == "workflow_run" else None
    numbers = []
    for pr in pages("pulls?state=open&base=main"):
        number, head = pr["number"], pr["head"]["sha"]
        if sha and head != sha:
            continue
        if event == "schedule":
            check = existing(head, app)
            if check and (check["external_id"] or "").startswith(f"{number}:{head}:"):
                if check["conclusion"] == "success" or binding(check)[1]:
                    continue
        numbers.append(number)
    return numbers


def main():
    if os.environ["GITHUB_REF"] != "refs/heads/main":
        raise ValueError("Expected protected main")
    event = os.environ["GITHUB_EVENT_NAME"]
    payload = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
    if sys.argv[1:] == ["--targets"]:
        numbers = targets(event, payload, os.environ.get("APP_ID"))
        if not all(type(n) is int and n > 0 for n in numbers) or len(numbers) > 256:
            raise ValueError("Invalid review batch. Refresh individual PRs.")
        with open(os.environ["GITHUB_OUTPUT"], "a") as out:
            print("numbers=" + json.dumps(numbers), file=out)
        return

    app, reviewer = os.environ["APP_ID"], os.environ["REVIEWER_ID"]
    if not app.isdecimal() or not reviewer.isdecimal():
        raise ValueError("Expected numeric IDs")
    review(int(os.environ["PR_NUMBER"]), event, payload, app, reviewer)


if __name__ == "__main__":
    main()

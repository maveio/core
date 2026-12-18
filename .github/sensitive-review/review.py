"""Run from trusted main only. Never check out a pull request or consume CI artifacts."""
import hashlib
import json
import os
import re
import subprocess
from pathlib import Path

from policy import PATHS, SIGNALS

NAME = "Sensitive changes"
ACTION = "confirm-sensitive"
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


def report(number, sha, groups, approved=False):
    title = "No sensitive changes detected"
    summary = [f"PR #{number} · `{sha}`"]
    if groups:
        title = "Confirmed by designated reviewer" if approved else "Personal confirmation required"
        if not approved:
            summary += ["Review all categories and the diff before confirming. Only the designated "
                        "reviewer can confirm. If the button is unavailable, post this exact PR comment:",
                        f"`/confirm-sensitive {sha}`"]
        for group, paths in sorted(groups.items()):
            # Quote untrusted names, including newlines, bidi controls and Markdown fences.
            names = [json.dumps(p, ensure_ascii=True).replace("`", "\\u0060") for p in paths]
            summary.append(f"### {group} ({len(paths)})\n```text\n" + "\n".join(names) + "\n```")
    else:
        summary.append("No matching paths or changed lines. This is a heuristic, not a semantic review.")
    text = "\n\n".join(summary)
    if len(text.encode()) > 64000:
        return dict(status="completed", conclusion="failure", actions=[],
                    output=dict(title="Split this PR to review all files",
                                summary="Too many matches to display safely. No approval accepted."))
    pending = bool(groups) and not approved
    return dict(status="completed", conclusion="action_required" if pending else "success",
                output=dict(title=title, summary=text),
                actions=[dict(label="Confirm changes", description="Confirm all categories for this revision",
                              identifier=ACTION)] if pending else [])


def confirmation(event, payload, reviewer, number, sha, check):
    if not reviewer.isdecimal() or not check or check["conclusion"] != "action_required":
        return False
    sender = payload["sender"]
    if sender["type"] != "User" or str(sender["id"]) != reviewer:
        return False
    if event == "check_run":
        return (payload["action"] == "requested_action" and
                payload["requested_action"]["identifier"] == ACTION and
                payload["check_run"]["id"] == check["id"])
    if event == "issue_comment":
        comment = payload["comment"]
        return (payload["action"] == "created" and "pull_request" in payload["issue"] and
                payload["issue"]["number"] == number and comment["user"]["id"] == sender["id"] and
                comment["body"].strip() == f"/confirm-sensitive {sha}")
    return False


def api(path, body=None, method="GET"):
    args = ["gh", "api", "repos/" + os.environ["GITHUB_REPOSITORY"] + "/" + path]
    if body is not None:
        args += ["-X", method, "--input", "-"]
    result = subprocess.check_output(args, input=json.dumps(body).encode() if body else None)
    return json.loads(result)


def pages(path, key=None):
    for page in range(1, 1001):
        data = api(f"{path}&per_page=100&page={page}")
        rows = data[key] if key else data
        yield from rows
        if len(rows) < 100:
            return
    raise ValueError("Incomplete pagination")


def existing(sha, app):
    checks = pages(f"commits/{sha}/check-runs?app_id={app}&filter=latest", "check_runs")
    return next((c for c in checks if str(c["app"]["id"]) == app and c["name"] == NAME), None)


def revision(pr):
    if pr["state"] == "open" and pr["base"]["ref"] == "main":
        return pr["base"]["sha"], pr["head"]["sha"]


def review(number, event, payload, app, reviewer):
    endpoint = f"pulls/{number}"
    current = revision(api(endpoint))
    if not current:
        return
    base, head = current
    check = existing(head, app)
    if event == "schedule" and check and check["external_id"].startswith(f"{number}:{head}:"):
        return
    # Fetch data with the read-only workflow token. No checkout, filters or PR scripts.
    subprocess.run(["git", "-c", "credential.helper=!gh auth git-credential", "fetch",
                    "--no-tags", "--no-recurse-submodules", "origin", f"refs/pull/{number}/head"],
                   env={**os.environ, "GH_TOKEN": os.environ["READ_TOKEN"]}, check=True)
    if git("rev-parse", "FETCH_HEAD").decode().strip() != head:
        raise ValueError("Head changed during fetch")
    groups = inspect(base, head)
    digest = hashlib.sha256(json.dumps(groups, sort_keys=True).encode()).hexdigest()
    identity = f"{number}:{head}:{digest}"
    same = check and check["external_id"] == identity
    approved = same and (check["conclusion"] == "success" or
                         confirmation(event, payload, reviewer, number, head, check))
    if event in ("issue_comment", "check_run") and not approved:
        return
    if same and check["conclusion"] == "success":
        return
    body = report(number, head, groups, approved)
    if revision(api(endpoint)) != current:
        raise ValueError("PR changed during inspection")
    if check:
        api(f"check-runs/{check['id']}", dict(body, external_id=identity), "PATCH")
    else:
        api("check-runs", dict(body, head_sha=head, name=NAME, external_id=identity), "POST")


def main():
    event = os.environ["GITHUB_EVENT_NAME"]
    payload = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
    app, reviewer = os.environ["APP_ID"], os.environ["REVIEWER_ID"]
    if os.environ["GITHUB_REF"] != "refs/heads/main" or not app.isdecimal() or not reviewer.isdecimal():
        raise ValueError("Expected protected main and numeric IDs")
    if event in ("check_run", "issue_comment") and str(payload["sender"]["id"]) != reviewer:
        return
    if event == "check_run":
        if str(payload["check_run"]["app"]["id"]) != app:
            return
        numbers = [int(payload["check_run"]["external_id"].split(":")[0])]
    elif event == "issue_comment":
        numbers = [payload["issue"]["number"]]
    elif event == "workflow_dispatch" and payload["inputs"].get("number"):
        numbers = [int(payload["inputs"]["number"])]
    else:
        sha = payload["workflow_run"]["head_sha"] if event == "workflow_run" else None
        numbers = [p["number"] for p in pages("pulls?state=open&base=main")
                   if not sha or p["head"]["sha"] == sha]
    failed = []
    for number in numbers:
        try:
            review(number, event, payload, app, reviewer)
        except (ValueError, KeyError, subprocess.CalledProcessError) as error:
            print(f"PR #{number}: {type(error).__name__}")
            failed.append(number)
    if failed:
        raise RuntimeError(f"Unable to verify PRs {failed}")


if __name__ == "__main__":
    main()

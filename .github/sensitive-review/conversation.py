"""Render and validate the single Conversation comment belonging to an App check."""
import json
import re

MARKER = re.compile(r"<!-- sensitive-review:(\d+):([a-f0-9]{24}) -->")
LIMIT = 62000
WAIT = "Allow a few seconds for the check to turn green."


def is_bot(comment):
    user = comment["user"]
    return (user["id"] == 41898282 and user["type"] == "Bot"
            and user["login"] == "github-actions[bot]")


def files_by_category(groups):
    sections = []
    for group, paths in sorted(groups.items()):
        # Keep filenames in fenced text, even with embedded newlines or Markdown.
        names = [json.dumps(p, ensure_ascii=True)[1:-1].replace("`", "\\u0060")
                 .replace("@", "\\u0040").replace("<", "\\u003c") for p in paths]
        files = "```text\n" + "\n".join(names) + "\n```"
        label = f"{group} ({len(paths)})"
        if len(paths) > 5:
            sections.append(f"<details><summary>{label}</summary>\n\n{files}\n\n</details>")
        else:
            sections.append(f"**{label}**\n\n{files}")
    return "\n\n".join(sections)


def render(number, sha, check_id, nonce, files, state, login=None):
    marker = f"<!-- sensitive-review:{check_id}:{nonce} -->"
    title = f"### Sensitive changes · #{number} · `{sha[:12]}`"
    if state == "failure":
        return f"{marker}\n{title}\n\nToo many matches to display safely. Split this PR."
    if not files:
        return f"{marker}\n{title}\n\nNo sensitive changes detected on this revision."
    if state == "success":
        reviewer = f"@{login}" if login else "the designated reviewer"
        decision = f"**Confirmed by {reviewer}.**"
    elif state == "processing":
        decision = ("**Processing confirmation…** Wait for the check to turn green.\n\n"
                    f"If it stays pending, post a new comment with `/confirm-sensitive {sha}`.")
    else:
        decision = (f"- [ ] I confirm all changes listed above for `{sha[:12]}`.\n\n"
                    f"Only the designated reviewer can confirm. {WAIT}\n\n"
                    "<details><summary>Can't use the checkbox?</summary>\n\n"
                    "Post this as a new comment on this PR:\n\n"
                    f"```text\n/confirm-sensitive {sha}\n```\n\n</details>")
    return f"{marker}\n{title}\n\n{files}\n\n{decision}"


def confirmed(payload, reviewer, number, sha, expected, live, attempt):
    """Only trust a fresh event. A checked box at rest is never authorization."""
    sender, comment = payload["sender"], payload["comment"]
    issue = payload["issue"]
    if (attempt != "1" or sender["type"] != "User" or str(sender["id"]) != reviewer
            or "pull_request" not in issue or issue["number"] != number
            or not live or live["id"] != comment["id"]
            or live["updated_at"] != comment["updated_at"] or live["body"] != comment["body"]):
        return False

    if payload["action"] == "created":
        return (comment["user"]["id"] == live["user"]["id"] == sender["id"]
                and comment["body"].strip() == f"/confirm-sensitive {sha}")

    if payload["action"] != "edited" or not expected or not is_bot(comment) or not is_bot(live):
        return False
    before = payload.get("changes", {}).get("body", {}).get("from", "")
    after = comment["body"].replace("\r\n", "\n")
    # Previously posted prompts must remain usable without rewriting open PRs.
    before = before.replace("\r\n", "\n")
    legacy = "Wait for the check to turn green.".join(expected.rsplit(WAIT, 1))
    if before == legacy:
        expected = before
    checked = "\n- [x] I confirm ".join(expected.rsplit("\n- [ ] I confirm ", 1))
    return before == expected and checked != expected and after == checked

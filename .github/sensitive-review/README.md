# Sensitive changes

This optional GitHub check flags changes that may affect migrations, public API
responses, the generated media manifest or encoding and renditions.
It also protects its own rules and workflow access. The check lists matching
paths per category. One confirmation covers all categories on the current
head commit. A new head needs a fresh check, even for an unrelated edit.

Review the diff, then use **Confirm changes** in the App's check. If GitHub
does not deliver the button event, post the exact `/confirm-sensitive <full SHA>`
command shown there as a new PR comment. Only the configured numeric user ID
can confirm, including on their own pull requests. Editing comments or
rerunning the workflow cannot grant approval.

## Maintainer setup

1. Use a dedicated GitHub App installed solely on this repository. Grant
   pull requests read and checks write, with no webhook or hosting required.
2. Protect main. Restrict the `sensitive-review` environment to the **branch**
   `main` only. Set the environment secret `REVIEW_APP_PRIVATE_KEY` and
   environment variables `REVIEW_APP_CLIENT_ID`, `REVIEW_APP_ID` and
   `SENSITIVE_REVIEWER_ID`. Never expose the key as a repository secret.
3. Set the repository variable `SENSITIVE_REVIEW_ENABLED=true`. Run
   **Check sensitive changes** on main with the number blank. Verify every
   open PR targeting main received a check from this App. Only then require
   **Sensitive changes** from this specific App in the rules for main.
   Remove the requirement before disabling the workflow.
4. For skipped CI or changes of base, run the workflow with the PR number
   or wait for the six-hour sweep. Stacked PRs are evaluated against main
   once they target it. GitHub attaches checks to commits, so identical
   head SHAs share check results. Protect the App and repository settings.

The workflow uses trusted main code and treats CI events solely as notifications.
It reads Git objects without checking out PR code. Both sides of a rename
are inspected. Path rules deliberately include shared modules, so a change can
be flagged even when output is unchanged. Changed-line patterns supplement
these rules. New abstractions, dependencies and indirect behavior outside
those patterns can be missed. Update `policy.py` and test with
`python3 -B .github/sensitive-review/test_review.py`.

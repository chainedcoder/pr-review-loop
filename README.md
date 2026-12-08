# GitHub PR review loop

Install GitHub CLI and the official Antigravity CLI, then sign in with
the accounts you want to use. Copy `review-config.example.json` to
`review-config.json` and replace the example repository with your own
`owner/repo` entries. Configured repositories, review reports, and
credentials stay local. Copy `repos.example.json` to `repos.json` only
if you also plan to use the optional second-opinion watcher.

[GitHub CLI](https://cli.github.com/) ·
[Antigravity CLI](https://antigravity.google/docs/cli/tutorial/)

## Automatic Gemini reviews across projects

`Review-Prs.ps1` checks PRs you opened in the repositories in
`review-config.json`. It skips draft PRs and fork branches. It needs no PR
labels. Gemini 4 Neon is the default. Change the model slug in the config
or use a model slug for a particular repository. Set a repository to
`off` to pause it. New config is read on every poll.

On Windows, run:

```powershell
powershell -NoProfile -ExecutionPolicy RemoteSigned -File .\Review-Prs.ps1
powershell -NoProfile -ExecutionPolicy RemoteSigned -File .\Review-Prs.ps1 -Generate
powershell -NoProfile -ExecutionPolicy RemoteSigned -File .\Review-Prs.ps1 -Watch -Publish
```

### Start automatically at login

On Windows, run this once from the watcher folder. The task uses the
signed-in account and writes to `reports/startup-watcher.log`.

```powershell
powershell -NoProfile -ExecutionPolicy RemoteSigned -File .\Install-WindowsStartup.ps1
Start-ScheduledTask -TaskName 'Local Gemini PR Reviewer'
```

On macOS, keep the watcher in a stable path such as `~/Projects/pr-review-loop`.
Use Python 3.8 or later, GitHub CLI, and the official Antigravity CLI.
Run `gh auth login` and sign into Antigravity once. From the watcher
folder, run:

```sh
python3 review_prs.py --baseline
python3 review_prs.py --install-startup
```

The baseline skips existing PR revisions and is optional for a fresh
installation. The LaunchAgent starts immediately and on subsequent logins.
To remove it, run `python3 review_prs.py --remove-startup`. To preview the
eligible PRs on a Mac, run `python3 review_prs.py`. Keep `reports/` to
retain baselines and review state across reboots. Use one publishing
machine per repo to keep a single review queue.

The commands list eligible PRs, generate local reviews, and continuously
review and post inline findings, respectively. Publishing uses your
current GitHub CLI identity and submits a comment review. Test whether
your Claude Desktop Auto-fix reacts to that identity. GitHub Apps are
another supported comment source if it does not. Keep this machine
running for continuous reviews. Ctrl+C stops the watcher.

Run once with `-Baseline` before starting if you want to skip existing PR
revisions. New pushes to those PRs still get reviewed.

The reviewer processes one time per commit, up to four revisions per PR.
Large diffs are left for manual review. Reports stay under `reports/auto`.
Add `ai-needs-human` if you need to pause review for a PR. Resolve any
failed request before removing the corresponding attempt marker.
The publisher only posts findings and leaves branch changes and merge to
the original author chat and you.

If Antigravity authored a PR, you can still use Gemini as reviewer in
a fresh run. Use Antigravity's in-chat schedule to read comments in the
original author chat. A Claude reviewer backend is not configured.

The optional second-opinion watcher polls the repositories in
`repos.json`. It examines open, same-repository, non-draft PRs labeled
`ai-loop` and reads GitHub without posting there.

## Keep the author in the original desktop chat

Enable Codex automatic review for all eligible PRs in each selected repo.
Set the review trigger to new commits where available. This GitHub
integration runs independently of the local watcher and its labels.

- **Claude Desktop author:** Open the PR from your local Code session.
  In that session's Changes card, use the PR's menu to enable local
  Auto-fix. Claude Desktop can address new review comments from eligible
  GitHub authors, including GitHub Apps, in that local session. Anthropic
  documents this toggle per PR.
- **Antigravity Desktop author:** Ask the chat that opened the PR to use
  `/schedule` to poll that specific PR for new Codex findings. Have it
  evaluate new findings, push targeted fixes to the existing branch,
  and stop once checks are green and actionable threads are resolved,
  after three fix rounds, or when it needs your judgment. The timer wakes
  the original chat. Include this instruction when asking it to open
  the PR if you want a single handoff. Leave the merge to you.

This is separate from the optional local second-opinion watcher below.

[Claude Desktop PR monitoring](https://code.claude.com/docs/en/desktop#monitor-pull-request-status) ·
[Antigravity in-chat scheduling](https://antigravity.google/docs/commands/schedule/)

## Optional watcher and cloud Auto-fix

1. In GitHub, install or configure the Codex and Claude GitHub apps using
   **Only select repositories**. Select the repos you want each service to
   access. The local JSON allowlist is independent of these app permissions.
2. In Codex settings, enable **Review code** for the chosen repo. For a
   per-PR trial, post `@codex review` yourself. For automatic reviews, check
   the repo and personal automatic-review settings and select the trigger
   for new commits where available. Codex's automatic trigger can apply to
   other eligible PRs in that repo regardless of the watcher's labels.
3. In Claude Desktop **Code**, start a **Cloud** session, give it the PR
   link, and ask it to enable **Auto-fix** for that PR. Ask Claude to verify
   each finding, run targeted tests, push fixes to the existing branch,
   stop after three fix rounds or an unresolved disagreement, and leave
   merge to you. The round count is a prompt instruction. To enforce a
   hard stop, turn off Auto-fix in the PR's Changes menu. Removing
   `ai-loop` only removes the PR from the local watcher.
4. Add `ai-loop` to the PR. Create the label in GitHub if it does not
   exist. Add `ai-needs-human` to suspend local second opinions, or
   `ai-second-opinion` to request one. Resolve a disputed finding or reply
   with the second opinion after reviewing it. Keep required CI and
   approvals in GitHub and merge there when ready.

[Codex GitHub reviews](https://learn.chatgpt.com/docs/third-party/github) ·
[Claude PR Auto-fix](https://code.claude.com/docs/en/claude-code-on-the-web#auto-fix-pull-requests) ·
[GitHub app access](https://docs.github.com/en/apps/using-github-apps/reviewing-and-modifying-installed-github-apps)

## Run on Windows

From this directory, use an authenticated GitHub CLI:

```powershell
powershell -NoProfile -ExecutionPolicy RemoteSigned -File .\Watch-Pr.ps1
powershell -NoProfile -ExecutionPolicy RemoteSigned -File .\Watch-Pr.ps1 -Watch -Antigravity
```

The first command checks once. The second polls every three minutes while
the terminal is open. Ctrl+C stops polling. With `-Antigravity`, both opt-in
labels authorize sending the current PR diff and latest Codex inline finding
on that commit to Google Antigravity. A report is saved locally under
`reports/`. Remove `ai-second-opinion` after the review if it should apply
only to the current commit. Large diffs use the manual prompt in
`Second-opinion.md`. The CLI session denies command, file, web, and MCP
access, so the opinion is limited to the supplied evidence.

The watcher locates Google's normal Windows CLI install, falling back to
`agy` on PATH. If the CLI asks for sign-in, run
`& "$env:LOCALAPPDATA/agy/bin/agy.exe"` and use Google's normal sign-in.
Each PR commit gets one automated attempt. A `.md.attempt` without a report
means it failed or was interrupted. Check the error and delete only that
attempt file if you want to retry. Reports are local and may contain private
code details.

[Google Antigravity terms](https://antigravity.google/terms/) ·
[Official headless CLI](https://antigravity.google/docs/cli/headless/)

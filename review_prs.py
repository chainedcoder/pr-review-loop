"""Run the local Gemini review workflow without PowerShell."""

import argparse
import fcntl
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import time


ROOT = Path(__file__).resolve().parent
REPORTS = ROOT / "reports"
LABEL = "local.gemini-pr-reviewer"
REPO = re.compile(r"[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_][A-Za-z0-9_.-]*")
MODEL = re.compile(r"gemini-[a-z0-9-]+")


def run(args, *, stdin=None, timeout=45):
    result = subprocess.run(args, cwd=ROOT, input=stdin, encoding="utf-8",
                            capture_output=True, timeout=timeout, check=False)
    if result.returncode:
        raise RuntimeError(f"{Path(args[0]).name} failed: {result.stderr.strip()[:500]}")
    return result.stdout


def eligible(pr, repo):
    head_repo = pr["head"]["repo"] or {}
    return (pr["state"] == "open" and not pr["draft"] and head_repo.get("full_name") == repo
            and all(label["name"] != "ai-needs-human" for label in pr["labels"]))


def gemini(agy, model, diff):
    payload = json.dumps({"event": "user", "message": {
        "content": f"Review this diff for concrete regressions or correctness bugs.\n\n{diff}"
    }}) + "\n"
    output = run([
        agy, "--settings", str(ROOT / "antigravity-settings.json"),
        "--agent", "pr-reviewer", "--model", model, "--disable-slash-commands",
        "--input-format", "stream-json", "--output-format", "stream-json", "--print-timeout", "120s",
    ], stdin=payload, timeout=150)
    events = [json.loads(line) for line in output.splitlines() if line.strip()]
    init = next(event["init"] for event in events if event["event"] == "init")
    result = next(event["result"] for event in reversed(events) if event["event"] == "result")
    if init.get("agent") != "pr-reviewer" or init.get("permission_mode") != "strict" or result["status"] != "SUCCESS":
        raise ValueError("Antigravity did not return a successful restricted review.")
    response = re.sub(r"\A```(?:json)?\s*|\s*```\Z", "", result["response"].strip())
    findings = json.loads(response)["findings"]
    if not isinstance(findings, list) or len(findings) > 5:
        raise ValueError("Invalid findings list.")
    for finding in findings:
        if (not isinstance(finding["path"], str) or not finding["path"]
                or type(finding["line"]) is not int or finding["line"] < 1
                or not isinstance(finding["body"], str) or not finding["body"].strip()
                or len(finding["body"]) > 1500):
            raise ValueError("Invalid inline finding.")
    return findings


def review(gh, agy, repo, number, model, limit, mode):
    endpoint = f"repos/{repo}/pulls/{number}"
    pr = json.loads(run([gh, "api", endpoint]))
    if not eligible(pr, repo):
        return
    head, base = pr["head"]["sha"], pr["base"]["sha"]
    if not re.fullmatch(r"[0-9a-f]{40}", head):
        raise ValueError("Invalid PR commit.")
    directory = REPORTS / "auto" / repo / str(number)
    baseline = directory / "starting-revision.txt"
    if mode == "baseline":
        directory.mkdir(parents=True, exist_ok=True)
        if not baseline.exists():
            baseline.write_text(head, encoding="ascii")
        return
    if baseline.exists() and baseline.read_text(encoding="ascii").strip() == head:
        return
    print(f"{pr['html_url']} [{head[:8]}] {model}")
    if mode == "list":
        return

    directory.mkdir(parents=True, exist_ok=True)
    report = directory / f"{head}.json"
    with (directory / "review.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if not report.exists():
            attempt = directory / f"{head}.json.attempt"
            if attempt.exists() or len(list(directory.glob("*.attempt"))) >= limit:
                return
            diff = run([gh, "pr", "diff", str(number), "-R", repo, "--color", "never"])
            if not diff or len(diff) > 60000:
                print(f"{repo}#{number}: empty or oversized diff.")
                return
            current = json.loads(run([gh, "api", endpoint]))
            if not eligible(current, repo) or (current["head"]["sha"], current["base"]["sha"]) != (head, base):
                return
            attempt.touch(exist_ok=False)
            saved = {"model": model, "base": base, "findings": gemini(agy, model, diff)}
            temporary = report.with_suffix(".json.tmp")
            temporary.write_text(json.dumps(saved), encoding="utf-8")
            temporary.replace(report)

        posted = directory / f"{head}.json.posted"
        if mode != "publish" or posted.exists():
            return
        saved = json.loads(report.read_text(encoding="utf-8-sig"))
        if not saved["findings"]:
            return
        marker = f"<!-- local-pr-review:{head} -->"
        reviews = f"{endpoint}/reviews"
        if marker in run([gh, "api", reviews, "--paginate", "--jq", ".[].body"]):
            posted.touch()
            return
        publish_attempt = directory / f"{head}.json.publish-attempt"
        if publish_attempt.exists():
            print(f"{repo}#{number}: check the previous publishing attempt.")
            return
        current = json.loads(run([gh, "api", endpoint]))
        if not eligible(current, repo) or (current["head"]["sha"], current["base"]["sha"]) != (head, saved["base"]):
            return
        comments = [{"path": item["path"], "line": item["line"], "side": "RIGHT",
                     "body": item["body"].replace("@", "\uff20")} for item in saved["findings"]]
        body = {"commit_id": head, "event": "COMMENT", "comments": comments,
                "body": f"Automated Gemini PR review ({saved['model']}).\n\n{marker}"}
        publish_attempt.touch(exist_ok=False)
        print(run([gh, "api", "--method", "POST", reviews, "--input", "-", "--jq", ".html_url"],
                  stdin=json.dumps(body)).strip())
        posted.touch()


def scan(gh, agy, mode):
    config = json.loads((ROOT / "review-config.json").read_text(encoding="utf-8-sig"))
    limit = config["maxRevisionsPerPr"]
    if type(limit) is not int or not 1 <= limit <= 10 or not MODEL.fullmatch(config["model"]):
        raise ValueError("Set a Gemini model slug and a revision limit from 1 to 10.")
    for repo, model in config["repositories"].items():
        if not REPO.fullmatch(repo):
            raise ValueError(f"Invalid repository: {repo}")
        if model == "off":
            continue
        if model == "gemini":
            model = config["model"]
        if not MODEL.fullmatch(model):
            raise ValueError(f"Invalid Gemini model: {model}")
        try:
            items = json.loads(run([gh, "pr", "list", "-R", repo, "--author", "@me", "--limit", "100",
                                    "--json", "number,isDraft,isCrossRepository"]))
        except (RuntimeError, subprocess.TimeoutExpired, ValueError) as exc:
            print(f"{repo}: {exc}", file=sys.stderr)
            continue
        for item in items:
            if item["isDraft"] or item["isCrossRepository"]:
                continue
            try:
                review(gh, agy, repo, item["number"], model, limit, mode)
            except (RuntimeError, OSError, subprocess.TimeoutExpired, ValueError, KeyError, StopIteration) as exc:
                print(f"{repo}#{item['number']}: {exc}", file=sys.stderr)


def startup(gh, agy, enable):
    if sys.platform != "darwin":
        raise ValueError("Use the Windows installer on Windows.")
    domain = f"gui/{os.getuid()}"
    destination = Path.home() / "Library" / "LaunchAgents" / f"{LABEL}.plist"
    if subprocess.run(["launchctl", "print", f"{domain}/{LABEL}"], capture_output=True).returncode == 0:
        run(["launchctl", "bootout", f"{domain}/{LABEL}"])
    if not enable:
        destination.unlink(missing_ok=True)
        return
    destination.parent.mkdir(parents=True, exist_ok=True)
    REPORTS.mkdir(exist_ok=True)
    job = {
        "Label": LABEL,
        "ProgramArguments": [sys.executable, "-u", str(Path(__file__).resolve()), "--watch", "--publish",
                             "--gh", gh, "--agy", agy],
        "WorkingDirectory": str(ROOT),
        "RunAtLoad": True,
        "KeepAlive": True,
        "ThrottleInterval": 60,
        "StandardOutPath": str(REPORTS / "watcher-macos.log"),
        "StandardErrorPath": str(REPORTS / "watcher-macos-errors.log"),
    }
    destination.write_bytes(plistlib.dumps(job))
    run(["launchctl", "bootstrap", domain, str(destination)])
    run(["launchctl", "print", f"{domain}/{LABEL}"])
    print(f"Enabled {LABEL} at login.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group()
    for mode in ("baseline", "generate", "publish", "install-startup", "remove-startup"):
        modes.add_argument(f"--{mode}", action="store_true")
    parser.add_argument("--watch", action="store_true")
    parser.add_argument("--gh", default=shutil.which("gh"))
    parser.add_argument("--agy", default=shutil.which("agy") or str(Path.home() / ".local/bin/agy"))
    args = parser.parse_args()
    if args.remove_startup:
        startup(None, None, False)
        return
    if not args.gh or not Path(args.gh).is_file():
        parser.error("Install GitHub CLI and run gh auth login.")
    if (args.generate or args.publish or args.install_startup) and not Path(args.agy).is_file():
        parser.error("Install the official Antigravity CLI and sign in.")
    if args.install_startup:
        run([args.gh, "api", "user", "--jq", ".login"])
        startup(args.gh, args.agy, True)
        return
    mode = next((key for key in ("baseline", "generate", "publish") if getattr(args, key)), "list")
    if mode == "baseline" and args.watch:
        parser.error("--baseline runs once.")
    while True:
        scan(args.gh, args.agy, mode)
        if not args.watch:
            break
        time.sleep(300)


if __name__ == "__main__":
    main()

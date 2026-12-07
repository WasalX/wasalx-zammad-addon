# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

"""Validate pull request metadata from the Actions event or a local draft."""

import argparse
import json
from pathlib import Path
import re
import sys


TITLE_LIMIT = 70
STATUS = r"wip|draft|do not merge|dnm|todo|blocked|in progress"
STATUS_TAG = re.compile(rf"\[(?:{STATUS})\]|\((?:{STATUS})\)|\b(?:{STATUS})\s*:", re.I)
ISO_DATE = re.compile(r"\b[0-9]{4}-[0-9]{2}-[0-9]{2}\b")
HTML_COMMENT = re.compile(r"<!--.*?(?:-->|\Z)", re.S)
ISSUE = re.compile(r"(?:Closes|Refs)\s+#[1-9][0-9]*", re.I)
NO_ISSUE = re.compile(r"No issue:\s*(.*)", re.I)
FIELDS = ("What", "Why", "Test", "Changelog")
LABEL = re.compile(r"^(?:\*\*)?(" + "|".join(FIELDS) + r")(?:\*\*)?:(?:\*\*)?(.*)$")
EXEMPT_AUTHORS = {"dependabot[bot]", "renovate[bot]", "app/dependabot", "app/renovate"}


def title_errors(title):
    if not title.strip():
        return ["PR title must be non-empty."]

    errors = []
    if len(title) > TITLE_LIMIT:
        errors.append(f"PR title must be at most {TITLE_LIMIT} characters.")
    if title.splitlines() != [title]:
        errors.append("PR title must be a single line.")
    if STATUS_TAG.search(title):
        errors.append("PR title must omit status tags such as [WIP], WIP:, and DRAFT:.")
    if ISO_DATE.search(title):
        errors.append("PR title must omit YYYY-MM-DD dates.")
    return errors


def has_text(value):
    return bool(re.sub(r"[\s*_~`>#-]+", "", value))


def body_errors(body):
    lines = [
        line.strip() for line in HTML_COMMENT.sub("", body).splitlines() if line.strip()
    ]
    errors = []
    first_line = lines[0] if lines else ""
    reason = NO_ISSUE.fullmatch(first_line)
    if not ISSUE.fullmatch(first_line) and not (reason and has_text(reason[1])):
        errors.append(
            "The PR body's first non-empty line must be Closes #n, Refs #n, or No issue: <reason>."
        )

    filled = set()
    for index, line in enumerate(lines):
        field = LABEL.match(line)
        if not field:
            continue
        if has_text(field[2]):
            filled.add(field[1])
        elif index + 1 < len(lines):
            next_line = lines[index + 1]
            if (
                not next_line.startswith("#")
                and not LABEL.match(next_line)
                and has_text(next_line)
            ):
                filled.add(field[1])

    errors.extend(
        f"The PR body needs a non-empty {field}: field."
        for field in FIELDS
        if field not in filled
    )
    return errors


def read_event(path):
    try:
        event = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, ValueError):
        raise ValueError("Cannot read the pull request event JSON.") from None
    pr = event.get("pull_request") if isinstance(event, dict) else None
    if not isinstance(pr, dict):
        raise ValueError("The event JSON must contain a pull_request object.")
    title, body, user = pr.get("title"), pr.get("body"), pr.get("user")
    if not isinstance(title, str) or (body is not None and not isinstance(body, str)):
        raise ValueError(
            "The pull request must have a string title and a string or null body."
        )
    author = user.get("login") if isinstance(user, dict) else None
    if not isinstance(author, str) or not author.strip():
        raise ValueError("The pull request must have an author login.")
    return title, body or "", author


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--event", type=Path, help="GitHub Actions pull request event JSON"
    )
    parser.add_argument("--title", help="Local pull request title")
    parser.add_argument(
        "--body-file", type=Path, help="Local UTF-8 pull request body file"
    )
    parser.add_argument("--author", help="Local pull request author's GitHub login")
    args = parser.parse_args()

    if args.event is not None:
        if any(
            value is not None for value in (args.title, args.body_file, args.author)
        ):
            parser.error(
                "--event cannot be combined with --title, --body-file, or --author"
            )
        try:
            title, body, author = read_event(args.event)
        except ValueError as error:
            parser.error(str(error))
    else:
        if args.title is None or args.body_file is None:
            parser.error("Provide --event or both --title and --body-file")
        title, author = args.title, args.author or ""
        try:
            body = args.body_file.read_text(encoding="utf-8")
        except (OSError, UnicodeError):
            parser.error("Cannot read the UTF-8 pull request body file")

    if author.strip().lower() in EXEMPT_AUTHORS:
        print("PR format check exempt for dependency update bots.")
        return 0
    errors = title_errors(title) + body_errors(body)
    if errors:
        for error in errors:
            print(error, file=sys.stderr)
        print("See .github/pull_request_template.md and DELIVERY.md.", file=sys.stderr)
        return 1
    print("PR format check passed.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

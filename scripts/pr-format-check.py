# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

"""Validate pull request metadata from the Actions event or a local draft."""

import argparse
import json
from pathlib import Path
import re
import sys


TITLE_LIMIT = 70
STATUS = r"wip|draft|do\s+not\s+merge|dnm|todo|blocked|in\s+progress"
BRACKETED_STATUS = rf"(?:\[(?:{STATUS})\]|\((?:{STATUS})\))"
STATUS_TAG = re.compile(
    rf"^(?:{BRACKETED_STATUS}|(?:{STATUS})\s*:)|{BRACKETED_STATUS}$", re.I
)
ISO_DATE = re.compile(r"\b[0-9]{4}-[0-9]{2}-[0-9]{2}\b")
HTML_COMMENT = re.compile(r"<!--.*?(?:-->|\Z)", re.S)
ISSUE_VERB = r"(?:Closes|Refs)"
ISSUE_CLAUSE = rf"{ISSUE_VERB}\s+(?:[A-Za-z0-9._-]+/[A-Za-z0-9._-]+)?#[1-9][0-9]*"
ISSUE = re.compile(rf"{ISSUE_CLAUSE}(?:\s*,\s*{ISSUE_CLAUSE})*", re.I | re.ASCII)
ISSUE_START = re.compile(rf"^{ISSUE_VERB}\s+\S*#", re.I)
NO_ISSUE = re.compile(r"No issue:\s*(.*)", re.I)
BLOCK_PREFIX = re.compile(
    r"^(?:(?P<heading>#{1,6})(?:\s+|$)|(?:[-+*]|[0-9]{1,9}[.)])(?:\s+|$)|>\s*)"
)
LEADING_EMPHASIS = re.compile(r"^(\*{1,3}|_{1,3})(?![\s*_])(.+?)(?<!\s)\1(?![*_])")
FIELDS = ("What", "Why", "Test", "Changelog")
LABEL = re.compile(r"^(" + "|".join(FIELDS) + r"):(.*)$")
EXEMPT_AUTHORS = {"dependabot[bot]", "renovate[bot]", "app/dependabot", "app/renovate"}


def title_errors(title):
    if not title.strip():
        return ["PR title must be non-empty."]

    errors = []
    if len(title) > TITLE_LIMIT:
        errors.append(f"PR title must be at most {TITLE_LIMIT} characters.")
    if title.splitlines() != [title]:
        errors.append("PR title must be a single line.")
    if STATUS_TAG.search(title.strip()):
        errors.append("PR title must omit status tags such as [WIP], WIP:, and DRAFT:.")
    if ISO_DATE.search(title):
        errors.append("PR title must omit YYYY-MM-DD dates.")
    return errors


def has_text(value):
    return bool(re.sub(r"[\s*_~`>#=+-]+", "", value))


def normalize_markdown(line):
    heading = False
    while prefix := BLOCK_PREFIX.match(line):
        heading = heading or prefix["heading"] is not None
        line = line[prefix.end() :]
    if heading:
        line = re.sub(r"\s+#+$", "", line)
    while emphasis := LEADING_EMPHASIS.match(line):
        line = emphasis[2] + line[emphasis.end() :]
    return line, heading


def body_errors(body):
    lines = [
        normalize_markdown(line.strip())
        for line in HTML_COMMENT.sub("", body).splitlines()
        if line.strip()
    ]
    errors = []
    first_line = lines[0][0] if lines else ""
    reason = NO_ISSUE.fullmatch(first_line)
    if not ISSUE.fullmatch(first_line) and not (reason and has_text(reason[1])):
        errors.append(
            "The PR body's first non-empty line must be a comma-separated list of Closes or Refs "
            "issue references (such as #n or owner/repo#n), or No issue: <reason>."
        )

    filled = set()
    current_field = None
    for line, heading in lines:
        field = LABEL.match(line)
        if field:
            current_field, value = field.groups()
        elif heading or ISSUE_START.match(line) or NO_ISSUE.fullmatch(line):
            current_field = None
            continue
        else:
            value = line
        if current_field and has_text(value):
            filled.add(current_field)
            current_field = None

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

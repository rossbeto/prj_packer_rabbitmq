"""rmqdefs hash | render | validate | diff.

Exit codes: 0 ok; 1 the document fails validation (or diff found differences with --exit-code);
2 bad input (unreadable file, invalid JSON, unset variable, usage).

Passwords are read from stdin or from a named environment variable, never from argv: the process
list is readable by every local user.
"""

import argparse
import os
import sys
from collections.abc import Sequence
from pathlib import Path

from rmqdefs import DefinitionsError
from rmqdefs.diff import diff
from rmqdefs.hashing import ALGORITHMS, DEFAULT_ALGORITHM, hash_password
from rmqdefs.render import load_json, render, write_private
from rmqdefs.validate import validate


def _cmd_hash(args: argparse.Namespace) -> int:
    if args.password_env:
        password = os.environ.get(args.password_env, "")
        if not password:
            raise DefinitionsError(f"environment variable {args.password_env} is unset or empty")
    else:
        password = sys.stdin.readline().rstrip("\r\n")
        if not password:
            raise DefinitionsError("no password on stdin")
    print(hash_password(password, args.algorithm))
    return 0


def _report(findings: Sequence[object], strict: bool) -> int:
    for f in findings:
        print(f, file=sys.stderr)
    errors = [f for f in findings if str(f).startswith("error:")]
    return 1 if errors or (strict and findings) else 0


def _cmd_render(args: argparse.Namespace) -> int:
    doc = render(load_json(args.template))
    rc = _report(validate(doc, allow_external=args.allow_external), strict=False)
    if rc:
        print("render: the rendered document fails validation; nothing written", file=sys.stderr)
        return rc
    write_private(args.output, doc)
    print(f"render: wrote {args.output} (mode 0600, {len(doc.get('users', []))} users)", file=sys.stderr)
    return 0


def _cmd_validate(args: argparse.Namespace) -> int:
    findings = validate(load_json(args.file), allow_external=args.allow_external)
    rc = _report(findings, args.strict)
    if rc == 0:
        print(f"validate: {args.file} ok ({len(findings)} warnings)", file=sys.stderr)
    return rc


def _cmd_diff(args: argparse.Namespace) -> int:
    try:
        lines = diff(load_json(args.old), load_json(args.new))
    except ValueError as exc:
        raise DefinitionsError(str(exc)) from None
    for line in lines:
        print(line)
    return 1 if lines and args.exit_code else 0


def parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="rmqdefs", description=__doc__.split("\n", 1)[0], allow_abbrev=False)
    sub = p.add_subparsers(dest="command", required=True)

    h = sub.add_parser("hash", allow_abbrev=False, help="hash one password (stdin, or --password-env VAR)")
    h.add_argument("--algorithm", choices=sorted(ALGORITHMS), default=DEFAULT_ALGORITHM)
    h.add_argument("--password-env", metavar="VAR", help="read the password from this variable")
    h.set_defaults(func=_cmd_hash)

    r = sub.add_parser(
        "render", allow_abbrev=False, help="template + environment -> definitions (0600), then validate"
    )
    r.add_argument("template", type=Path)
    r.add_argument("-o", "--output", type=Path, required=True)
    r.add_argument("--allow-external", action="store_true", help="bindings may name objects not in the file")
    r.set_defaults(func=_cmd_render)

    v = sub.add_parser(
        "validate", allow_abbrev=False, help="check a definitions document; one line per finding"
    )
    v.add_argument("file", type=Path)
    v.add_argument("--allow-external", action="store_true", help="bindings may name objects not in the file")
    v.add_argument("--strict", action="store_true", help="warnings fail too")
    v.set_defaults(func=_cmd_validate)

    d = sub.add_parser("diff", allow_abbrev=False, help="added/removed/changed objects between two documents")
    d.add_argument("old", type=Path)
    d.add_argument("new", type=Path)
    d.add_argument("--exit-code", action="store_true", help="exit 1 when there are differences")
    d.set_defaults(func=_cmd_diff)
    return p


def main(argv: Sequence[str] | None = None) -> int:
    args = parser().parse_args(argv)
    try:
        rc: int = args.func(args)
    except DefinitionsError as exc:
        print(f"rmqdefs: {exc}", file=sys.stderr)
        return 2
    return rc


if __name__ == "__main__":  # pragma: no cover
    sys.exit(main())

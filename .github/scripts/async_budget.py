"""Fail on a Swift function whose awaits times lines is over the limit.

    async_budget.py <dir>...

LLVM's coroutine split copies an async function's body once per suspension point,
and at -Onone nothing shrinks the body first, so a debug build pays about awaits x
lines per function. NetworkTest's run() of 268 awaits over 2,333 lines took over
24 GB to compile and the macOS CI build from 4 to 29 minutes (#313).

Awaits in a closure count toward the func or init that holds it. Top-level code is
not counted: main.swift's 21 awaits over 4,656 lines compile in 7 s, its variables
being globals.
"""

import os
import re
import sys

LIMIT = 50_000

TOKEN = re.compile(
    r"\bfunc\s+(?P<func>[^\s(<]+)|(?P<init>(?<![.\w])init\b)[?!]?(?=\s*[(<])|\bawait\b|[{}()\n]"
    # A declaration that ends the one before it without a body (a protocol requirement).
    r"|(?P<other>\b(?:var|let|case|subscript|struct|class|enum|protocol|extension|actor)\b)")


class ParseError(Exception):
    pass


def code_only(src):
    """src with comments and string literals blanked, newlines kept. An
    interpolation's code stays."""
    out = []
    i, n = 0, len(src)
    # ("str", hashes, multiline) for a literal, ("code", paren depth) for an interpolation.
    stack = []
    while i < n:
        c = src[i]
        if stack and stack[-1][0] == "str":
            _, hashes, multi = stack[-1]
            close = ('"""' if multi else '"') + "#" * hashes
            if src.startswith(close, i):
                stack.pop()
                i += len(close)
                continue
            if c == "\n" and not multi:
                raise ParseError(f"unterminated string on line {src.count(chr(10), 0, i) + 1}")
            esc = "\\" + "#" * hashes
            if src.startswith(esc, i):
                j = i + len(esc)
                if src.startswith("(", j):
                    stack.append(("code", 1))
                    i = j + 1
                else:
                    i = j + 1
                continue
            out.append("\n" if c == "\n" else " ")
            i += 1
            continue
        if src.startswith("//", i):
            j = src.find("\n", i)
            i = n if j < 0 else j
            continue
        if src.startswith("/*", i):
            depth, i = 1, i + 2
            while depth:
                if i >= n:
                    raise ParseError("unterminated comment")
                if src.startswith("/*", i):
                    depth, i = depth + 1, i + 2
                elif src.startswith("*/", i):
                    depth, i = depth - 1, i + 2
                else:
                    out.append("\n" if src[i] == "\n" else " ")
                    i += 1
            continue
        m = re.match(r'(#*)("""|")', src[i:i + 64])
        if m:
            stack.append(("str", len(m.group(1)), m.group(2) == '"""'))
            i += m.end()
            if stack[-1][2]:
                # A multiline literal's content starts on the next line.
                j = src.find("\n", i)
                i = n if j < 0 else j
            continue
        if stack and c in "()":
            kind, depth = stack.pop()
            depth += 1 if c == "(" else -1
            if depth:
                stack.append((kind, depth))
            else:
                i += 1
                continue
        out.append(c)
        i += 1
    if stack:
        raise ParseError("unterminated string")
    return "".join(out)


def functions(src):
    """(name, first line, lines, awaits) of each func and init body in src."""
    found = []
    frames = []  # [name, or None for any other brace, first line, awaits]
    pending = None  # (name, paren depth) of a declaration whose body comes next
    parens, line = 0, 1
    for m in TOKEN.finditer(code_only(src)):
        t = m.group(0)
        if t == "\n":
            line += 1
        elif t == "(":
            parens += 1
        elif t == ")":
            parens -= 1
        elif t == "await":
            named = [f for f in frames if f[0]]
            if named:
                named[-1][3] += 1
        elif t == "{":
            if pending and pending[1] == parens:
                frames.append([pending[0], line, line, 0])
                pending = None
            else:
                frames.append([None, line, line, 0])
        elif t == "}":
            if not frames:
                raise ParseError(f"unbalanced }} on line {line}")
            name, first, _, awaits = frames.pop()
            if name:
                found.append((name, first, line - first + 1, awaits))
            pending = None
        elif m.group("func") or m.group("init"):
            pending = (m.group("func") or "init", parens)
        elif pending and pending[1] == parens:
            pending = None
    if frames:
        raise ParseError(f"{len(frames)} unclosed {{ at end of file")
    return found


def main():
    if not sys.argv[1:]:
        sys.exit(__doc__)
    failed = False
    seen = 0
    for root in sys.argv[1:]:
        if not os.path.isdir(root):
            sys.exit(f"async_budget.py: no directory {root}")
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames[:] = sorted(d for d in dirnames if not d.startswith("."))
            for name in sorted(filenames):
                if not name.endswith(".swift"):
                    continue
                path = os.path.join(dirpath, name)
                seen += 1
                with open(path, encoding="utf-8") as f:
                    src = f.read()
                try:
                    found = functions(src)
                except ParseError as e:
                    print(f"::error file={path}::async_budget.py cannot read this file: {e}")
                    failed = True
                    continue
                for fn, first, lines, awaits in found:
                    if awaits * lines > LIMIT:
                        print(f"::error file={path},line={first}::{fn} has {awaits} awaits over {lines} lines "
                              f"({awaits * lines:,}, limit {LIMIT:,}). LLVM copies an async function's body "
                              f"per await, so give its parts async funcs of their own.")
                        failed = True
    if not seen:
        sys.exit("async_budget.py: no .swift files under " + " ".join(sys.argv[1:]))
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
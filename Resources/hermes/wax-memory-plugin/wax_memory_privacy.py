"""Scrubs text Hermes captures on its own before it reaches Wax.

The same filter as `PrivateContentFilter.swift`, which covers the other hosts. Both run the
cases in `tests/privacy_filter_cases.json`: change a pattern in both, and add a case.
"""

from __future__ import annotations

import re
from typing import Any, List, Pattern, Tuple

REDACTION_MARKER = "[redacted]"

# A quoted value, which may hold escaped quotes.
_QUOTED = r"""(?:"[^"\\]*(?:\\[\s\S][^"\\]*)*"|'[^'\\]*(?:\\[\s\S][^'\\]*)*')"""
# A value up to the next space. A quote ends it unless more of the value follows.
_WORD = r"""[^\s"']+(?:["'](?![\s"',;:)}\]>]|$)[^\s"']+)*"""
# A value after a key. One that is redacted already stays as it is.
_VALUE = r"""(?:\[redacted\]|""" + _QUOTED + r"""|["']?""" + _WORD + ")"
# What a credential is called, or what its name ends with.
_NAME = (
    r"(?:password|passwd|passphrase|secret|token|[_-](?:pass|pwd)"
    r"|(?:api|auth|access|private|secret|encryption)[_-]?key)"
)
# Between a name and its value: `=`, `:`, `:=`, `==` or `=>`, but not the `::` of a scope.
_ASSIGN = r"""\\*["']?\s*(?:[:=]={1,2}|=>|=|:(?!:))\s*"""
# Space between the words of a command, which can go on after a backslash.
_GAP = r"(?:\s|\\\n)+"
# The rest of a command, up to where the same command starts again.
_CURL = r"\bcurl\b(?:\\\n|(?!\bcurl\b)[^\n])*?\s(?:-[A-Za-z]{0,10}[uU]\s*|--(?:proxy-)?user(?:=|" + _GAP + "))"
_MYSQL = r"\b(?:mysql|mariadb)(?:\\\n|(?!\b(?:mysql|mariadb))[^\n])*?\s-p"

_PRIVATE_OPEN = re.compile(r"<private>", re.IGNORECASE)
_PRIVATE_CLOSE = re.compile(r"</private>", re.IGNORECASE)

# Each pattern with the text that replaces it.
_SECRET_PATTERNS: List[Tuple[Pattern[str], str]] = [
    # Authorization headers. First, because `token: Bearer abc` is also a name and a value.
    (
        re.compile(
            r"""(?i)\b(authorization["']?\s*:\s*["']?(?:bearer|basic|token)\s+)[A-Za-z0-9._~+/=-]+"""
        ),
        r"\1" + REDACTION_MARKER,
    ),
    (re.compile(r"(?i)\b(bearer\s+)[A-Za-z0-9._~+/=-]{16,}"), r"\1" + REDACTION_MARKER),
    # ENV_NAME=value where the uppercase name looks like a credential, also as a JSON key.
    (
        re.compile(
            r"\b((?=[A-Z0-9_]*(?:TOKEN|SECRET|PASSWORD|PASSWD|PASSPHRASE|API_?KEY|ACCESS_?KEY|PRIVATE_?KEY"
            r"|CREDENTIAL|_(?:PASS|PWD)(?![A-Z0-9_])))[A-Z0-9_]+" + _ASSIGN + ")" + _VALUE
        ),
        r"\1" + REDACTION_MARKER,
    ),
    # password=value / "api_key": "value" / dbPassword: value in any case.
    (re.compile("(?i)(" + _NAME + _ASSIGN + ")" + _VALUE), r"\1" + REDACTION_MARKER),
    # --password value
    (
        re.compile(r"(?i)(?<!\S)(--?[\w-]*?" + _NAME + _GAP + ")(?:" + _QUOTED + r"|(?![\-|&;<>\\])" + _WORD + ")"),
        r"\1" + REDACTION_MARKER,
    ),
    # scheme://user:password@host, but not the port in http://host:80?mail=a@b
    (
        re.compile(r"""(://[^\s:/@"']*:)(?!\d{1,5}[?#,;<>()\[\]])[^\s/"']+@"""),
        r"\1" + REDACTION_MARKER + "@",
    ),
    # curl -u 'user:password', then curl -u user:password
    (re.compile("(" + _CURL + r"""(["'])[^\s:"']+:)[^\n]*?(?=\2)"""), r"\1" + REDACTION_MARKER),
    (re.compile("(" + _CURL + r"""["']?[^\s:"']+:)""" + _VALUE), r"\1" + REDACTION_MARKER),
    # mysql -ppassword, sshpass -p password
    (re.compile("(" + _MYSQL + r"|\bsshpass\s+-p\s*)" + _VALUE), r"\1" + REDACTION_MARKER),
    # Well-known key prefixes.
    (re.compile(r"\bsk-[A-Za-z0-9_-]{16,}"), REDACTION_MARKER),
    (re.compile(r"\bgh[pousr]_[A-Za-z0-9]{20,}"), REDACTION_MARKER),
    (re.compile(r"\bgithub_pat_[A-Za-z0-9_]{20,}"), REDACTION_MARKER),
    (re.compile(r"\bxox[abposr]-[A-Za-z0-9-]{10,}"), REDACTION_MARKER),
    (re.compile(r"\bAKIA[0-9A-Z]{16}\b"), REDACTION_MARKER),
    (
        re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z ]*PRIVATE KEY-----|$)"),
        REDACTION_MARKER,
    ),
]


def scrub(text: Any) -> str:
    """Removes private spans, then redacts obvious credentials.

    Call this before shortening text: half a key no longer looks like one.
    """
    if not text:
        return ""
    scrubbed = strip_private(str(text))
    for pattern, replacement in _SECRET_PATTERNS:
        scrubbed = pattern.sub(replacement, scrubbed)
    return scrubbed


def strip_private(text: str) -> str:
    """Removes `<private>` spans. One that never closes drops everything after it."""
    kept: List[str] = []
    position = 0
    while True:
        opened = _PRIVATE_OPEN.search(text, position)
        if opened is None:
            kept.append(text[position:])
            return "".join(kept)
        kept.append(text[position : opened.start()])
        closed = _PRIVATE_CLOSE.search(text, opened.end())
        if closed is None:
            return "".join(kept)
        position = closed.end()

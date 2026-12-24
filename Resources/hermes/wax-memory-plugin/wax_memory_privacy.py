"""Scrubs text Hermes captures on its own before it reaches Wax.

The same filter as `PrivateContentFilter.swift`, which covers the other hosts. Both run the
cases in `tests/privacy_filter_cases.json`: change a pattern in both, and add a case.
"""

from __future__ import annotations

import re
from typing import Any, List, Pattern, Tuple

REDACTION_MARKER = "[redacted]"

# A value after a key: scrubbed already, quoted, or up to the next space or quote.
_VALUE = r"""(\[redacted\]|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|["']?[^\s"']+)"""

_PRIVATE_OPEN = re.compile(r"<private>", re.IGNORECASE)
_PRIVATE_CLOSE = re.compile(r"</private>", re.IGNORECASE)

# Each pattern with the text that replaces it.
_SECRET_PATTERNS: List[Tuple[Pattern[str], str]] = [
    # ENV_NAME=value where the uppercase name looks like a credential, also as a JSON key.
    (
        re.compile(
            r"\b([A-Z0-9_]*(?:TOKEN|SECRET|PASSWORD|PASSWD|API_?KEY|ACCESS_?KEY|PRIVATE_?KEY|CREDENTIALS?)[A-Z0-9_]*)"
            r"""(["']?\s*[=:]\s*)""" + _VALUE
        ),
        r"\1\2" + REDACTION_MARKER,
    ),
    # password=value / "api_key": "value" in any case (exact words only).
    (
        re.compile(
            r"(?i)\b(password|passwd|secret|api[_-]?key|access[_-]?token|auth[_-]?token)"
            r"""(["']?\s*[=:]\s*)""" + _VALUE
        ),
        r"\1\2" + REDACTION_MARKER,
    ),
    # --password value
    (
        re.compile(
            r"(?i)(?<!\S)(--?(?:password|passwd|passphrase|token|secret|api[_-]?key|access[_-]?token|auth[_-]?token)\s+)"
            r"""("(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[^\s"'\-|&;<>][^\s"']*)"""
        ),
        r"\1" + REDACTION_MARKER,
    ),
    # scheme://user:password@host
    (re.compile(r"""(://[^\s:/@"']*:)[^\s/"']+@"""), r"\1" + REDACTION_MARKER + "@"),
    # curl -u user:password
    (
        re.compile(r"""(\bcurl\b[^\n]*?\s(?:-[A-Za-z]*u\s*|--(?:proxy-)?user(?:\s+|=))["']?[^\s:"']+:)[^\s"']+"""),
        r"\1" + REDACTION_MARKER,
    ),
    # mysql -ppassword, sshpass -p password
    (
        re.compile(r"(\b(?:mysql|mariadb)[\w-]*\b[^\n]*?\s-p|\bsshpass\s+-p\s*)" + _VALUE),
        r"\1" + REDACTION_MARKER,
    ),
    # Authorization headers.
    (
        re.compile(
            r"""(?i)\b(authorization["']?\s*:\s*["']?(?:bearer|basic|token)\s+)[A-Za-z0-9._~+/=-]+"""
        ),
        r"\1" + REDACTION_MARKER,
    ),
    (re.compile(r"(?i)\b(bearer\s+)[A-Za-z0-9._~+/=-]{16,}"), r"\1" + REDACTION_MARKER),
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

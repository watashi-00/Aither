#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""ASCII UI formatting helpers for Aither benchmarks.

Provides a consistent, terminal-friendly visual layout for all benchmark
outputs using only ASCII characters (+, -, |, #, >).

This module is the single place where terminal presentation lives. Machine
consumable artifacts (CSV, JSON) are intentionally never decorated.
"""

from __future__ import annotations

from typing import Optional


def header(title: str, subtitle: Optional[str] = None) -> str:
    """Return an ASCII block header."""
    width = len(title) + 2
    lines = []
    lines.append("+" + "-" * width + "+")
    lines.append("| " + title + " |")
    lines.append("+" + "-" * width + "+")
    if subtitle:
        lines.append("| " + subtitle + " |")
        lines.append("+" + "-" * width + "+")
    return "\n".join(lines)


def section(title: str) -> str:
    """Return a section header."""
    return "\n# " + title + "\n"


def progress_bar(completed: int, total: int, width: int = 40) -> str:
    """Return an ASCII progress bar."""
    if total <= 0:
        return ""
    filled = int(width * completed / total)
    bar = "#" * filled + "-" * (width - filled)
    pct = int(100 * completed / total)
    return f"[{bar}] {pct:3d}% ({completed}/{total})"


def status_line(label: str, value: str) -> str:
    """Return a single aligned status line."""
    return f"{label}: {value}"


def table_header(columns: list[str]) -> str:
    """Return an ASCII table header row and its separator."""
    header = " | ".join(columns)
    sep = "-+-".join("-" * len(c) for c in columns)
    return header + "\n" + sep


def table_row(columns: list[str]) -> str:
    """Return an ASCII table data row."""
    return " | ".join(columns)


def summary_box(title: str, items: list[tuple[str, str]]) -> str:
    """Return an ASCII summary box."""
    width = max(len(title) + 2, max((len(k) + len(v) + 4 for k, v in items), default=0))
    lines = []
    lines.append("+" + "-" * width + "+")
    lines.append("| " + title + " " * (width - len(title) - 2) + "|")
    lines.append("+" + "-" * width + "+")
    for label, value in items:
        text = f"{label}: {value}"
        lines.append("| " + text + " " * (width - len(text) - 2) + "|")
    lines.append("+" + "-" * width + "+")
    return "\n".join(lines)


def rule() -> str:
    """Return a horizontal rule."""
    return "-" * 60


def separator(char: str = "-", width: int = 60) -> str:
    """Return a separator line."""
    return char * width


def status_block(title: str, items: list[tuple[str, str]]) -> str:
    """Return a titled status block with key/value lines."""
    lines = []
    lines.append(header(title))
    for label, value in items:
        lines.append("  " + status_line(label, value))
    lines.append("")
    return "\n".join(lines)


def progress_block(current: int, total: int, label: str = "Progress") -> str:
    """Return a progress line with bar and label."""
    return f"{label}: {progress_bar(current, total)}"


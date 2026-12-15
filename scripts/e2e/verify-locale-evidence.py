#!/usr/bin/env python3
"""Verifies that the real Chrome prompt observed during an E2E run used the expected
localization and that the app matched it through the installed locale.pak (match=pak).

Usage:
  verify-locale-evidence.py <lang_dir> <expected_locale> <expected_title> <expected_allow> <expected_cancel>

Reads <lang_dir>/artifacts/app-A.log (auto-allow scenario) and app-B.log (alert scenarios), prints
VERIFIED/FAIL lines, and writes <lang_dir>/observed.txt for the summary table.
"""
import os
import re
import sys


def normalize(text: str) -> str:
    return text.replace("\u00a0", " ").strip()


def first_prompt(log_path: str):
    try:
        handle = open(log_path, encoding="utf-8", errors="replace")
    except FileNotFoundError:
        return None
    with handle:
        for line in handle:
            if "event=prompt_detected " not in line:
                continue

            def quoted(name: str):
                match = re.search(name + r'="([^"]*)"', line)
                return match.group(1) if match else None

            generation = re.search(r"generation=(\d+)", line)
            match_kind = re.search(r"match=(\w+)", line)
            locale = re.search(r"locale=(\w+)", line)
            return {
                "title": quoted("title"),
                "allow": quoted("allow_title"),
                "cancel": quoted("cancel_title"),
                "generation": int(generation.group(1)) if generation else None,
                "match": match_kind.group(1) if match_kind else None,
                "locale": locale.group(1) if locale else None,
                "line": line.rstrip("\n"),
            }
    return None


def observed_sheets(log_path: str):
    titles = []
    try:
        handle = open(log_path, encoding="utf-8", errors="replace")
    except FileNotFoundError:
        return titles
    with handle:
        for line in handle:
            if "event=observed_sheets " not in line:
                continue
            match = re.search(r'titles="([^"]*)"', line)
            if match:
                titles.append(normalize(match.group(1)))
    return titles


def main() -> int:
    if len(sys.argv) != 6:
        print("usage: verify-locale-evidence.py <lang_dir> <locale> <title> <allow> <cancel>", file=sys.stderr)
        return 2
    lang_dir, expected_locale, expected_title, expected_allow, expected_cancel = sys.argv[1:6]
    artifacts = os.path.join(lang_dir, "artifacts")
    ok_all = True

    def check(name: str, log_path: str) -> bool:
        nonlocal ok_all
        prompt = first_prompt(log_path)
        if not prompt:
            print(f"  FAIL: {name}: no event=prompt_detected line in {log_path}")
            ok_all = False
            return False
        ok = True

        def expect(label, got, want):
            nonlocal ok
            if got != want:
                print(f"  FAIL: {name}: {label} got {got!r}, expected {want!r}")
                ok = False

        expect("locale", prompt["locale"], expected_locale)
        expect("title", normalize(prompt["title"] or ""), normalize(expected_title))
        expect("allow_title", prompt["allow"], expected_allow)
        expect("cancel_title", prompt["cancel"], expected_cancel)
        if prompt["match"] != "pak":
            print(f"  FAIL: {name}: match={prompt['match']!r}, expected 'pak' (locale.pak strings)")
            ok = False
        if normalize(expected_title) not in observed_sheets(log_path):
            print(
                f"  FAIL: {name}: observed_sheets did not log {normalize(expected_title)!r}"
            )
            ok = False
        if ok:
            print(
                f"  VERIFIED {name}: title={prompt['title']!r} allow_title={prompt['allow']!r} "
                f"cancel_title={prompt['cancel']!r} match={prompt['match']} locale={prompt['locale']} "
                f"generation={prompt['generation']}"
            )
        else:
            ok_all = False
        return ok

    prompt_a = first_prompt(os.path.join(artifacts, "app-A.log"))
    check("app-A.log", os.path.join(artifacts, "app-A.log"))
    check("app-B.log", os.path.join(artifacts, "app-B.log"))

    if prompt_a:
        with open(os.path.join(lang_dir, "observed.txt"), "w", encoding="utf-8") as handle:
            handle.write(
                "\t".join(
                    [
                        "PASS" if ok_all else "FAIL",
                        prompt_a["locale"] or "",
                        prompt_a["title"] or "",
                        prompt_a["allow"] or "",
                        prompt_a["cancel"] or "",
                        prompt_a["match"] or "",
                    ]
                )
                + "\n"
            )
    return 0 if ok_all else 1


if __name__ == "__main__":
    sys.exit(main())

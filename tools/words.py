#!/usr/bin/env python3
"""Тексты приложения: что не переведено и что уже не нужно.

Русский текст в коде служит ключом, переводы лежат в Shared/<язык>.lproj/Localizable.strings.
  words.py          проверить переводы и обновить русский файл
  words.py keys     напечатать все ключи
"""
import glob, json, os, re, sys

os.chdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
CYR = re.compile("[а-яёА-ЯЁ]")
SOURCES = ["App/*.swift", "Shared/*.swift", "Share/*.swift", "Widgets/*.swift", "Files/*.swift",
           "Packages/CloudCore/Sources/CloudArchive/Archive.swift"]


def literals(code):
    """Строки кода: (начало, конец, ключ). Вложенные в \\( ) идут отдельно."""
    found, i = [], 0

    def skip_expr(i):
        depth = 1
        while depth:
            c = code[i]
            if c == '"': i = literal(i); continue
            depth += (c == "(") - (c == ")")
            i += 1
        return i

    def literal(i):
        start, key = i, ""
        i += 1
        while code[i] != '"':
            if code[i] == "\\":
                if code[i + 1] == "(":
                    begin = i + 2
                    i = skip_expr(begin)
                    path = re.fullmatch(r"\\\.\$(\w+)", code[begin:i - 1])
                    key += "${%s}" % path[1] if path else "${applicationName}" if code[begin:i - 1] == ".applicationName" else "%@"
                    continue
                key += code[i:i + 2]; i += 2; continue
            key += code[i]; i += 1
        found.append((start, i + 1, key))
        return i + 1

    while i < len(code):
        if code.startswith("//", i): i = code.find("\n", i) if "\n" in code[i:] else len(code)
        elif code[i] == '"': i = literal(i)
        else: i += 1
    return [x for x in found if CYR.search(x[2])]


def keys():
    words, phrases = {}, {}
    for pattern in SOURCES:
        for path in sorted(glob.glob(pattern)):
            code = open(path).read()
            for start, _, key in literals(code):
                line = code[code.rfind("\n", 0, start) + 1:code.find("\n", start)]
                if "// не переводится" in line: continue
                (phrases if "${applicationName}" in key else words).setdefault(key, path)
    return words, phrases


def table(path):
    text = open(path).read() if os.path.exists(path) else ""
    return dict(re.findall(r'^"((?:[^"\\]|\\.)*)" = "((?:[^"\\]|\\.)*)";$', text, re.M))


def write(path, pairs):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    open(path, "w").write("".join('"%s" = "%s";\n' % p for p in pairs))


if __name__ == "__main__":
    words, phrases = keys()
    if sys.argv[1:] == ["keys"]:
        print("\n".join([*words, *phrases])); sys.exit()
    bad = 0
    for name, wanted, home in (("Localizable", words, "Shared"), ("AppShortcuts", phrases, "App")):
        write(f"{home}/ru.lproj/{name}.strings", [(k, k) for k in wanted])
        for language in ("uk", "en"):
            have = table(f"{home}/{language}.lproj/{name}.strings")
            for k in wanted:
                if k not in have: bad += 1; print(f"{language}: нет перевода: {k}  ({wanted[k]})")
                elif sorted(re.findall(r"\$\{\w+\}", k)) != sorted(re.findall(r"\$\{\w+\}", have[k])) or k.count("%@") != len(re.findall(r"%(?:\d\$)?@", have[k])):
                    bad += 1; print(f"{language}: не сходятся вставки: {k}")
            for k in have:
                if k not in wanted: bad += 1; print(f"{language}: лишнее: {k}")
    print("Не сходится: %d" % bad if bad else "Все тексты переведены: %d" % (len(words) + len(phrases)))
    sys.exit(bool(bad))

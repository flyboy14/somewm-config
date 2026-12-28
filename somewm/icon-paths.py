#!/usr/bin/env python3
"""Find icon files: icon-paths.py THEME SIZE NAME...  ->  "name<TAB>path" lines
(empty path = no such icon). Same choice as somewm's menubar.icon_theme, but
out of the compositor and with each directory listed only once.
"""
import os
import re
import sys

EXTS = ("png", "svg", "xpm")
HOME = os.path.expanduser("~")
DATA = [d for d in (os.environ.get("XDG_DATA_DIRS") or "/usr/local/share:/usr/share").split(":") if d]
BASES = [HOME + "/.icons", (os.environ.get("XDG_DATA_HOME") or HOME + "/.local/share") + "/icons"]
BASES += [d.rstrip("/") + "/icons" for d in DATA] + [d.rstrip("/") + "/pixmaps" for d in DATA]
if "/usr/share/pixmaps" not in BASES:
    BASES.append("/usr/share/pixmaps")
BASES = [b for b in BASES if os.path.isdir(b)]

listings, themes = {}, {}


def exists(directory, name):
    if "/" in name:
        return os.access(f"{directory}/{name}", os.R_OK)
    if directory not in listings:
        try:
            listings[directory] = set(os.listdir(directory))
        except OSError:
            listings[directory] = set()
    return name in listings[directory] and os.access(f"{directory}/{name}", os.R_OK)


def theme(name):
    """(subdirectories, parents, {subdirectory: keys})"""
    if name in themes:
        return themes[name]
    subdirs, parents, keys = [], [], {}
    for base in BASES:
        try:
            with open(f"{base}/{name}/index.theme", errors="replace") as f:
                lines = f.read().splitlines()
        except OSError:
            continue
        group = None
        for line in lines:
            m = re.match(r"^\[(.+)\]$", line)
            if m:
                group = m[1]
                continue
            k, sep, v = line.partition("=")
            if not sep or group is None:
                continue
            if group == "Icon Theme":
                if k == "Directories":
                    subdirs += [x for x in v.split(",") if x]
                elif k == "Inherits":
                    parents += [x for x in v.split(",") if x]
            elif k in ("Size", "MinSize", "MaxSize", "Threshold") and v.isdigit():
                keys.setdefault(group, {})[k] = int(v)
            elif k == "Type":
                keys.setdefault(group, {})[k] = v
        break
    themes[name] = (subdirs, parents, {g: k for g, k in keys.items() if "Size" in k})
    return themes[name]


def distance(k, want):
    """(matches, distance) of a subdirectory for the wanted size"""
    size, kind = k["Size"], k.get("Type", "Threshold")
    lo, hi, th = k.get("MinSize", size), k.get("MaxSize", size), k.get("Threshold", 2)
    if kind == "Fixed":
        return want == size, abs(want - size)
    if kind == "Scalable":
        return lo <= want <= hi, max(lo - want, want - hi, 0)
    if want < size - th:
        return False, lo - want
    if want > size + th:
        return False, want - hi
    return True, 0


def lookup(name, icon, want):
    subdirs, _, keys = theme(name)
    best, best_d = None, float("inf")
    sized = [(s, *distance(keys[s], want)) for s in subdirs if s in keys]
    for sub, ok, _ in sized:
        if ok:
            for base in BASES:
                for ext in EXTS:
                    if exists(f"{base}/{name}/{sub}", f"{icon}.{ext}"):
                        return f"{base}/{name}/{sub}/{icon}.{ext}"
    for sub, ok, d in sized:
        if not ok and d < best_d:
            for base in BASES:
                for ext in EXTS:
                    if exists(f"{base}/{name}/{sub}", f"{icon}.{ext}"):
                        best, best_d = f"{base}/{name}/{sub}/{icon}.{ext}", d
    return best


def chain(name, seen):
    if name not in seen:
        seen.append(name)
        for parent in theme(name)[1]:
            chain(parent, seen)
    return seen


def main():
    order, want = chain("hicolor", chain(sys.argv[1], [])), int(sys.argv[2])
    for icon in sys.argv[3:]:
        path = None
        if icon:
            for t in order:
                path = lookup(t, icon, want)
                if path:
                    break
            else:
                path = next((f"{b}/{icon}.{e}" for b in BASES for e in EXTS if exists(b, f"{icon}.{e}")), None)
        print(f"{icon}\t{path or ''}")


if __name__ == "__main__":
    main()

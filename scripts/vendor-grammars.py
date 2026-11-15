#!/usr/bin/env python3
"""Vendor Tree-sitter core and grammars into Packages/Grammars from the pins in its grammars.json.

Usage:
  python3 -I scripts/vendor-grammars.py            # fetch, stage, and replace the generated files
  python3 -I scripts/vendor-grammars.py --check    # regenerate and fail if the committed files differ
  python3 -I scripts/vendor-grammars.py --offline  # use only already-fetched sources

Every source is fetched at its pinned commit, and its tag is checked against that commit.
A release archive is checked against its SHA-256. Vendored files are copied byte for byte,
then the patches in Packages/Grammars/Patches are applied with `git apply`, which refuses to apply
a patch that does not match exactly. Any mismatch stops the script with an error.

Generated outputs (do not edit by hand):
  Packages/Grammars/Package.swift
  Packages/Grammars/Sources/                 core and one C target per grammar
  Packages/Grammars/Acknowledgements.md      licence notices for everything vendored
  Packages/Grammars/Tests/GrammarsTests/Languages.swift
  Sources/Highlighting/Queries/<language>/   highlights.scm and injections.scm, a resource
                                             of the Highlighting module

Fetched sources are cached in build/grammar-sources/, which git ignores.
Requires git, curl, and Python 3.9 or later. Needs network access unless --offline.
"""

from __future__ import annotations

import argparse
import filecmp
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PACKAGE = "Packages/Grammars"
QUERIES = "Sources/Highlighting/Queries"
GRAMMARS = os.path.join(ROOT, PACKAGE)
MANIFEST = os.path.join(GRAMMARS, "grammars.json")
DEFAULT_CACHE = os.path.join(ROOT, "build", "grammar-sources")
SCRIPT = "scripts/vendor-grammars.py"

# Paths, relative to the repository, that this script owns. --check compares exactly these.
GENERATED = [
    f"{PACKAGE}/Package.swift",
    f"{PACKAGE}/Sources",
    f"{PACKAGE}/Acknowledgements.md",
    f"{PACKAGE}/Tests/GrammarsTests/Languages.swift",
    QUERIES,
]

# Text a licence file must contain, by SPDX identifier. Unknown identifiers are an error,
# so adding a grammar under a new licence forces a look at its terms.
LICENSE_MARKERS = {
    "MIT": ["Permission is hereby granted, free of charge"],
    "Apache-2.0": ["Apache License", "Version 2.0"],
    "Unicode-DFS-2016": ["Unicode, Inc.", "Permission is hereby granted, free of charge"],
}

# A file with one of these names in a vendored folder must be listed in the manifest,
# so a licence that ships with the code always reaches Acknowledgements.md.
LICENSE_FILE = re.compile(r"^(LICEN[CS]E|COPYING|COPYRIGHT|NOTICE)([._-].*)?$", re.IGNORECASE)


def git_environment() -> dict[str, str]:
    """The environment for git: every inherited GIT_* variable removed, so a GIT_DIR or
    GIT_INDEX_FILE from a hook cannot point git at another repository, and no user or
    system config can change results."""
    env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    env.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1", GIT_TERMINAL_PROMPT="0", LC_ALL="C")
    return env


GIT_ENV = git_environment()


class VendorError(Exception):
    pass


def fail(message: str) -> None:
    raise VendorError(message)


def log(message: str) -> None:
    print(message, flush=True)


def run(args: list[str], cwd: str | None = None, check: bool = True) -> subprocess.CompletedProcess:
    result = subprocess.run(args, cwd=cwd, env=GIT_ENV, capture_output=True, text=True)
    if check and result.returncode != 0:
        fail(f"command failed ({result.returncode}): {' '.join(args)}\n{result.stderr.strip()}")
    return result


def sha256(path: str) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def read_text(path: str) -> str:
    with open(path, encoding="utf-8") as f:
        return f.read()


def write_text(path: str, text: str) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)


def copy_file(src: str, dst: str) -> None:
    """Copies bytes only, so timestamps and modes never differ between runs."""
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    shutil.copyfile(src, dst)
    os.chmod(dst, 0o644)


# MARK: - Manifest


def load_manifest() -> dict:
    manifest = json.loads(read_text(MANIFEST))
    sources = {}
    for source in manifest["sources"]:
        name = source["name"]
        if name in sources:
            fail(f"source {name} is listed twice")
        for key in ("repository", "tag", "commit", "license"):
            if not source.get(key):
                fail(f"source {name} has no {key}")
        if not re.fullmatch(r"[0-9a-f]{40}", source["commit"]):
            fail(f"source {name}: commit must be a full 40-character SHA")
        for spdx in [source["license"]] + [extra["license"] for extra in source.get("extraLicenses", [])]:
            if spdx not in LICENSE_MARKERS:
                fail(f"source {name}: licence {spdx} is not one this script knows how to check")
        sources[name] = source
    if manifest["core"] not in sources:
        fail(f"core source {manifest['core']} is not listed")
    seen_ids, seen_targets = set(), set()
    for language in manifest["languages"]:
        lid, target = language["id"], language["target"]
        if lid in seen_ids or target in seen_targets:
            fail(f"language {lid} or target {target} is listed twice")
        seen_ids.add(lid)
        seen_targets.add(target)
        if not re.fullmatch(r"[a-z][a-z0-9_]*", lid):
            fail(f"language id {lid} must be lower case letters, digits, and underscores")
        if not re.fullmatch(r"TS[A-Za-z0-9]+", target):
            fail(f"target {target} must start with TS")
        if language["source"] not in sources:
            fail(f"language {lid} names unknown source {language['source']}")
        if not language.get("highlights"):
            fail(f"language {lid} has no highlight queries")
    for patch in manifest.get("patches", []):
        if patch["target"] not in seen_targets | {"CTreeSitter"}:
            fail(f"patch {patch['file']} names unknown target {patch['target']}")
    manifest["sourcesByName"] = sources
    return manifest


# MARK: - Fetching


def fetch_git(source: dict, cache: str, offline: bool) -> str:
    name, commit, url = source["name"], source["commit"], source["repository"]
    path = os.path.join(cache, f"{name}@{commit[:12]}")
    if os.path.isdir(os.path.join(path, ".git")):
        head = run(["git", "rev-parse", "HEAD"], cwd=path).stdout.strip()
        dirty = run(["git", "status", "--porcelain", "--ignored"], cwd=path).stdout.strip()
        if head == commit and not dirty:
            return path
        log(f"  {name}: cached checkout is stale or modified; fetching again")
        shutil.rmtree(path)
    if offline:
        fail(f"{name} is not in the cache at {path}, and --offline was given")
    log(f"  fetching {name} {source['tag']} ({commit[:12]})")
    os.makedirs(path)
    try:
        run(["git", "init", "-q"], cwd=path)
        run(["git", "fetch", "-q", "--depth", "1", url, commit], cwd=path)
        run(["git", "-c", "advice.detachedHead=false", "checkout", "-q", "FETCH_HEAD"], cwd=path)
        head = run(["git", "rev-parse", "HEAD"], cwd=path).stdout.strip()
        if head != commit:
            fail(f"{name}: fetched {head}, expected {commit}")
    except VendorError:
        shutil.rmtree(path, ignore_errors=True)
        raise
    return path


def check_tag(source: dict) -> None:
    """Fails if the tag now names a different commit, which means the pin and the tag disagree."""
    tag = source["tag"]
    result = run(["git", "ls-remote", "--tags", source["repository"], f"refs/tags/{tag}", f"refs/tags/{tag}^{{}}"])
    refs = dict(reversed(line.split("\t")) for line in result.stdout.strip().splitlines() if line)
    if not refs:
        log(f"  warning: {source['name']}: tag {tag} no longer exists upstream; the commit pin still holds")
        return
    target = refs.get(f"refs/tags/{tag}^{{}}", refs.get(f"refs/tags/{tag}"))
    if target != source["commit"]:
        fail(f"{source['name']}: tag {tag} points at {target}, but the pin is {source['commit']}")


def download(url: str, expected_sha256: str, path: str, offline: bool) -> None:
    if os.path.exists(path) and sha256(path) == expected_sha256:
        return
    if offline:
        fail(f"{url} is not in the cache at {path}, and --offline was given")
    log(f"  downloading {url}")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    partial = path + ".partial"
    # -q must come first: it stops curl reading ~/.curlrc.
    result = subprocess.run(["curl", "-q", "--fail", "--silent", "--show-error", "--location", "--output", partial, url],
                            capture_output=True, text=True)
    if result.returncode != 0:
        fail(f"download failed: {url}\n{result.stderr.strip()}")
    actual = sha256(partial)
    if actual != expected_sha256:
        os.remove(partial)
        fail(f"checksum mismatch for {url}: got {actual}, expected {expected_sha256}")
    os.replace(partial, path)


def fetch_archive(source: dict, cache: str, offline: bool) -> str:
    archive = source["archive"]
    digest = archive["sha256"]
    base = os.path.join(cache, f"{source['name']}@sha256-{digest[:12]}")
    tarball = os.path.join(base, "archive.tar.gz")
    tree = os.path.join(base, "tree")
    marker = os.path.join(base, "extracted")
    download(archive["url"], digest, tarball, offline)
    if os.path.exists(marker) and read_text(marker) == digest:
        return tree
    shutil.rmtree(tree, ignore_errors=True)
    os.makedirs(tree)
    with tarfile.open(tarball, "r:gz") as tar:
        for member in tar.getmembers():
            target = os.path.realpath(os.path.join(tree, member.name))
            if not (target == os.path.realpath(tree) or target.startswith(os.path.realpath(tree) + os.sep)):
                fail(f"{source['name']}: archive member {member.name} escapes the extraction folder")
            if not (member.isfile() or member.isdir()):
                fail(f"{source['name']}: archive member {member.name} is not a regular file or folder")
            member.mode &= 0o755  # no setuid, setgid, or sticky bits
        # Python 3.12 and later also filter members themselves, and warn if no filter is given.
        tar.extractall(tree, **({"filter": "data"} if hasattr(tarfile, "data_filter") else {}))
    write_text(marker, digest)
    return tree


def fetch_all(manifest: dict, cache: str, offline: bool) -> dict[str, str]:
    log("Fetching sources")
    paths = {}
    for source in manifest["sources"]:
        if "archive" in source:
            paths[source["name"]] = fetch_archive(source, cache, offline)
        else:
            paths[source["name"]] = fetch_git(source, cache, offline)
        if not offline:
            check_tag(source)
    for notice in manifest.get("notices", []):
        file = notice["file"]
        path = os.path.join(cache, "notices", f"{notice['name']}@sha256-{file['sha256'][:12]}")
        download(file["url"], file["sha256"], path, offline)
        notice["licensePath"] = path
    return paths


# MARK: - Licences


def license_path(source: dict, tree: str) -> str:
    path = os.path.join(tree, source.get("licenseFile", "LICENSE"))
    if not os.path.isfile(path):
        fail(f"{source['name']}: no licence file at {source.get('licenseFile', 'LICENSE')}")
    check_license(source["name"], source["license"], path)
    return path


def check_listed_license(source: dict, rel: str) -> None:
    """Fails for a licence file in a vendored folder that the manifest does not list."""
    if not LICENSE_FILE.match(os.path.basename(rel)):
        return
    listed = {extra["path"] for extra in source.get("extraLicenses", [])}
    if os.path.normpath(rel) not in listed:
        fail(f"{source['name']}: vendored folder has licence file {rel}, which grammars.json does not list. "
             f"Add it to the source's extraLicenses, so Acknowledgements.md includes it.")


def check_license(name: str, spdx: str, path: str) -> None:
    text = read_text(path)
    for marker in LICENSE_MARKERS[spdx]:
        if marker not in text:
            fail(f"{name}: licence file does not look like {spdx} (missing {marker!r})")


# MARK: - Staging


def stage_core(manifest: dict, paths: dict[str, str], package: str) -> dict:
    core = manifest["sourcesByName"][manifest["core"]]
    tree = paths[core["name"]]
    dst = os.path.join(package, "Sources", "CTreeSitter")
    excludes = set(core.get("exclude", []))
    unused = set(excludes)
    for sub in ("src", "include"):
        src_root = os.path.join(tree, "lib", sub)
        for dirpath, dirnames, filenames in os.walk(src_root):
            dirnames.sort()
            for filename in sorted(filenames):
                src = os.path.join(dirpath, filename)
                rel = os.path.relpath(src, tree)
                matches = {e for e in excludes if rel == e or rel.startswith(e.rstrip("/") + "/")}
                if matches:
                    unused -= matches
                    continue
                check_listed_license(core, rel)
                copy_file(src, os.path.join(dst, sub, os.path.relpath(src, src_root)))
    if unused:
        fail(f"{core['name']}: exclude entries match no files: {', '.join(sorted(unused))}")
    copy_file(license_path(core, tree), os.path.join(dst, "LICENSE"))
    write_text(os.path.join(dst, "diffraction_checks.c"), assertion_check("CTreeSitter"))
    api = read_text(os.path.join(dst, "include", "tree_sitter", "api.h"))
    abi_max = int(re.search(r"#define TREE_SITTER_LANGUAGE_VERSION (\d+)", api).group(1))
    abi_min = int(re.search(r"#define TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION (\d+)", api).group(1))
    return {"abiMin": abi_min, "abiMax": abi_max}


def assertion_check(target: str) -> str:
    return f"""\
// Generated by {SCRIPT}.
// Grammar code runs in-process on untrusted input, so assertions stay on in every build:
// a crash is better than silent memory corruption. Package.swift passes -UNDEBUG, and this
// file stops the build if a build setting defines NDEBUG anyway.
#ifdef NDEBUG
#error "Tree-sitter targets must be built with assertions on. See {PACKAGE}/README.md."
#endif

// A symbol, so archiving the static library does not warn about an empty object file.
const int diffraction_{target}_assertions_enabled = 1;
"""

RELATIVE_INCLUDE = re.compile(r'^\s*#\s*include\s+"((?:\.\./)+[^"]+)"', re.MULTILINE)


def stage_language(language: dict, source: dict, tree: str, package: str, core: dict) -> dict:
    lid, target = language["id"], language["target"]
    grammar_dir = language.get("path", ".")
    src_root = os.path.normpath(os.path.join(tree, grammar_dir, "src"))
    dst_root = os.path.join(package, "Sources", target)
    if not os.path.isfile(os.path.join(src_root, "parser.c")):
        fail(f"{lid}: {source['name']} has no {grammar_dir}/src/parser.c at {source['tag']}")

    # The grammar's C sources and private headers keep their upstream layout under the target,
    # so includes such as "../../common/scanner.h" resolve without editing the file.
    copied = []
    for dirpath, dirnames, filenames in os.walk(src_root):
        dirnames.sort()
        for filename in sorted(filenames):
            src = os.path.join(dirpath, filename)
            rel = os.path.normpath(os.path.join(grammar_dir, "src", os.path.relpath(src, src_root)))
            check_listed_license(source, rel)
            if not filename.endswith((".c", ".h")):
                continue
            copy_file(src, os.path.join(dst_root, rel))
            copied.append(rel)
    for rel in list(copied):
        if not rel.endswith(".c"):
            continue
        for include in RELATIVE_INCLUDE.findall(read_text(os.path.join(dst_root, rel))):
            included = os.path.normpath(os.path.join(os.path.dirname(rel), include))
            if included.startswith(".."):
                fail(f"{lid}: {rel} includes {include}, which is outside the grammar's repository")
            src = os.path.join(tree, included)
            if not os.path.isfile(src):
                fail(f"{lid}: {rel} includes {include}, which does not exist upstream")
            for sibling in sorted(os.listdir(os.path.dirname(src))):
                check_listed_license(source, os.path.join(os.path.dirname(included), sibling))
            copy_file(src, os.path.join(dst_root, included))

    src_dir = os.path.normpath(os.path.join(grammar_dir, "src"))
    parser = read_text(os.path.join(dst_root, src_dir, "parser.c"))
    function = language.get("function", f"tree_sitter_{lid}")
    if not re.search(rf"\b{re.escape(function)}\s*\(\s*void\s*\)", parser):
        fail(f"{lid}: parser.c does not define {function}(void)")
    abi_match = re.search(r"#define LANGUAGE_VERSION (\d+)", parser)
    if not abi_match:
        fail(f"{lid}: parser.c has no LANGUAGE_VERSION")
    abi = int(abi_match.group(1))
    if not core["abiMin"] <= abi <= core["abiMax"]:
        fail(f"{lid}: grammar ABI {abi} is outside core's supported range {core['abiMin']}–{core['abiMax']}")

    has_scanner = os.path.isfile(os.path.join(dst_root, src_dir, "scanner.c"))
    license_name = source.get("licenseFile", "LICENSE")
    copy_file(license_path(source, tree), os.path.join(dst_root, license_name))
    write_text(os.path.join(dst_root, "diffraction_checks.c"), assertion_check(target))
    # The language function returns `const void *` so it does not clash with CTreeSitter's TSLanguage.
    write_text(os.path.join(dst_root, "include", f"{target}.h"),
               f"// Generated by {SCRIPT}.\n#pragma once\n\nconst void *{function}(void);\n")
    return {
        "id": lid,
        "target": target,
        "function": function,
        "srcDir": src_dir,
        "hasScanner": has_scanner,
        "abi": abi,
    }


def resolve_query(ref: str, paths: dict[str, str], manifest: dict) -> tuple[str, str]:
    """Returns the path of a query file reference and a label for its header comment."""
    name, _, rel = ref.partition(":")
    if name == "local":
        path = os.path.join(GRAMMARS, "LocalQueries", rel)
        label = f"{PACKAGE}/LocalQueries/{rel}"
    elif name in paths:
        path = os.path.join(paths[name], rel)
        label = f"{name} {manifest['sourcesByName'][name]['tag']}: {rel}"
    else:
        fail(f"query reference {ref} names an unknown source")
    if not os.path.isfile(path):
        fail(f"query file {ref} does not exist")
    return path, label


def stage_queries(language: dict, paths: dict[str, str], manifest: dict, stage: str) -> None:
    for kind in ("highlights", "injections"):
        refs = language.get(kind, [])
        if not refs:
            continue
        parts = [
            f"; Generated by {SCRIPT} from {PACKAGE}/grammars.json. Do not edit.\n"
            f"; Put local changes in {PACKAGE}/LocalQueries and list them in the manifest.\n"
            "; For a node captured by several patterns, the last pattern wins, so files are\n"
            "; concatenated from the most general to the most specific.\n"
        ]
        for ref in refs:
            path, label = resolve_query(ref, paths, manifest)
            body = read_text(path)
            parts.append(f"\n; ---- {label}\n\n{body if body.endswith(chr(10)) else body + chr(10)}")
        write_text(os.path.join(stage, QUERIES, language["id"], f"{kind}.scm"), "".join(parts))


def apply_patches(manifest: dict, package: str) -> None:
    for patch in manifest.get("patches", []):
        patch_path = os.path.join(GRAMMARS, patch["file"])
        target_dir = os.path.join(package, "Sources", patch["target"])
        if not os.path.isfile(patch_path):
            fail(f"patch file {patch['file']} does not exist")
        check = run(["git", "apply", "--check", "-p1", patch_path], cwd=target_dir, check=False)
        if check.returncode != 0:
            reverse = run(["git", "apply", "--check", "--reverse", "-p1", patch_path], cwd=target_dir, check=False)
            if reverse.returncode == 0:
                fail(f"patch {patch['file']} is already in {patch['target']}'s upstream source. "
                     f"Remove the patch and its manifest entry.\n  reason was: {patch['reason']}")
            fail(f"patch {patch['file']} no longer applies to {patch['target']}. "
                 f"Check whether upstream fixed the bug ({patch.get('upstream', 'no link')}), then "
                 f"update or remove the patch.\n  reason: {patch['reason']}\n{check.stderr.strip()}")
        run(["git", "apply", "-p1", patch_path], cwd=target_dir)
        log(f"  patched {patch['target']}: {patch['file']}")


# MARK: - Generated files


def package_swift(languages: list[dict]) -> str:
    def target(info: dict) -> str:
        sources = [f"{info['srcDir']}/parser.c"]
        if info["hasScanner"]:
            sources.append(f"{info['srcDir']}/scanner.c")
        sources.append("diffraction_checks.c")
        quoted = ", ".join(f'"{s}"' for s in sources)
        return (f"    .target(\n"
                f"      name: \"{info['target']}\",\n"
                f"      sources: [{quoted}],\n"
                f"      cSettings: thirdPartyC + [.headerSearchPath(\"{info['srcDir']}\")]\n"
                f"    ),\n")

    names = ",\n".join(f'        "{info["target"]}"' for info in languages)
    test_deps = ",\n".join(f'        "{info["target"]}"' for info in languages)
    return f"""// swift-tools-version: 6.0
// Generated by {SCRIPT} from {PACKAGE}/grammars.json. Do not edit.
import PackageDescription

/// Tree-sitter core and grammar code is third-party C. Its warnings are silenced so first-party
/// targets can treat warnings as errors, and assertions stay on in every configuration because
/// grammar code runs in-process on untrusted input (see README.md).
let thirdPartyC: [CSetting] = [.unsafeFlags(["-w", "-UNDEBUG"])]

let package = Package(
  name: "Grammars",
  platforms: [.macOS("26.0")],
  products: [
    .library(name: "CTreeSitter", targets: ["CTreeSitter"]),
    .library(
      name: "Grammars",
      targets: [
{names},
      ]
    ),
  ],
  targets: [
    .target(
      name: "CTreeSitter",
      sources: ["src/lib.c", "diffraction_checks.c"],
      cSettings: thirdPartyC + [
        .headerSearchPath("src"),
        .define("_POSIX_C_SOURCE", to: "200112L"),
        .define("_DEFAULT_SOURCE"),
        .define("_DARWIN_C_SOURCE"),
      ]
    ),
{"".join(target(info) for info in languages)}    .testTarget(
      name: "GrammarsTests",
      dependencies: [
        "CTreeSitter",
{test_deps},
      ]
    ),
  ],
  cLanguageStandard: .c11
)
"""


def languages_swift(languages: list[dict]) -> str:
    imports = "\n".join(f"import {info['target']}" for info in languages)
    cases = "\n".join(f"  case {info['id']}" for info in languages)
    loads = "\n".join(f"    case .{info['id']}: OpaquePointer({info['function']}())" for info in languages)
    abis = "\n".join(f"    case .{info['id']}: {info['abi']}" for info in languages)
    return f"""// Generated by {SCRIPT} from {PACKAGE}/grammars.json. Do not edit.

import CTreeSitter
{imports}

/// Every vendored grammar, for tests that check the vendoring.
enum VendoredLanguage: String, CaseIterable, Sendable {{
{cases}

  /// The grammar's `TSLanguage`, which lives for the whole process.
  var language: OpaquePointer {{
    switch self {{
{loads}
    }}
  }}

  /// The ABI version the vendoring script read from the grammar's `parser.c`.
  var abiVersion: UInt32 {{
    switch self {{
{abis}
    }}
  }}
}}
"""


def acknowledgements(manifest: dict, paths: dict[str, str], languages: list[dict]) -> str:
    used_for: dict[str, list[str]] = {}
    for info, language in zip(languages, manifest["languages"]):
        used_for.setdefault(language["source"], []).append(f"`{info['id']}` grammar ({info['target']})")
    core_name = manifest["core"]
    ordered = [manifest["sourcesByName"][core_name]] + sorted(
        (s for s in manifest["sources"] if s["name"] != core_name), key=lambda s: s["name"])

    out = [
        "# Acknowledgements\n\n",
        "Diffraction includes the following third-party software.\n",
        f"This file is generated by `{SCRIPT}` from `{PACKAGE}/grammars.json`. Do not edit it.\n",
    ]
    for source in ordered:
        name = source["name"]
        uses = ["Tree-sitter core library (CTreeSitter)"] if name == core_name else used_for.get(name, [])
        if name != core_name and not uses:
            uses = ["highlight queries only"]
        out.append(f"\n## {name}\n\n")
        out.append(f"- Repository: {source['repository']}\n")
        out.append(f"- Version: {source['tag']}, commit {source['commit']}\n")
        out.append(f"- Licence: {source['license']}\n")
        out.append(f"- Used for: {', '.join(uses)}\n")
        targets = {info["target"] for info, language in zip(languages, manifest["languages"])
                   if language["source"] == name}
        if name == core_name:
            targets.add("CTreeSitter")
        for patch in manifest.get("patches", []):
            if patch["target"] in targets:
                out.append(f"- Modified: {PACKAGE}/{patch['file']} ({patch['upstream']})\n")
        out.append("\n```text\n" + read_text(license_path(source, paths[name])).strip() + "\n```\n")
        for extra in source.get("extraLicenses", []):
            path = os.path.join(paths[name], extra["path"])
            check_license(extra["name"], extra["license"], path)
            out.append(f"\n## {extra['name']}\n\n")
            out.append(f"- Included in: {name}, at {extra['path']}\n")
            if extra.get("version"):
                out.append(f"- Version: {extra['version']}\n")
            out.append(f"- Licence: {extra['license']}\n")
            out.append(f"- Used for: {extra['usedFor']}\n")
            out.append("\n```text\n" + read_text(path).strip() + "\n```\n")
    for notice in manifest.get("notices", []):
        check_license(notice["name"], notice["license"], notice["licensePath"])
        out.append(f"\n## {notice['name']}\n\n")
        out.append(f"- Repository: {notice['repository']}\n")
        out.append(f"- Commit: {notice['commit']}\n")
        out.append(f"- Licence: {notice['license']}\n")
        out.append(f"- Used for: {notice['usedFor']}\n")
        out.append("\n```text\n" + read_text(notice["licensePath"]).strip() + "\n```\n")
    return "".join(out)


# MARK: - Compare and install


def tree_files(root: str) -> set[str]:
    if os.path.isfile(root):
        return {""}
    found = set()
    for dirpath, _, filenames in os.walk(root):
        for filename in filenames:
            if filename == ".DS_Store":
                continue
            found.add(os.path.relpath(os.path.join(dirpath, filename), root))
    return found


def differences(stage: str) -> list[str]:
    diffs = []
    for rel in GENERATED:
        new, old = os.path.join(stage, rel), os.path.join(ROOT, rel)
        new_files = tree_files(new) if os.path.exists(new) else set()
        old_files = tree_files(old) if os.path.exists(old) else set()
        for f in sorted(new_files | old_files):
            label = os.path.join(rel, f) if f else rel
            if f not in old_files:
                diffs.append(f"missing from the repository: {label}")
            elif f not in new_files:
                diffs.append(f"not produced by the script: {label}")
            elif not filecmp.cmp(os.path.join(new, f) if f else new, os.path.join(old, f) if f else old,
                                 shallow=False):
                diffs.append(f"differs: {label}")
    return diffs


def install(stage: str) -> None:
    for rel in GENERATED:
        src, dst = os.path.join(stage, rel), os.path.join(ROOT, rel)
        if os.path.isdir(dst):
            shutil.rmtree(dst)
        elif os.path.exists(dst):
            os.remove(dst)
        if os.path.isdir(src):
            shutil.copytree(src, dst, copy_function=shutil.copyfile)
        else:
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            shutil.copyfile(src, dst)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--check", action="store_true",
                        help="regenerate into a temporary folder and fail if the committed files differ")
    parser.add_argument("--offline", action="store_true", help="use only sources already in the cache")
    parser.add_argument("--cache", default=DEFAULT_CACHE, help=f"fetch cache (default: {DEFAULT_CACHE})")
    args = parser.parse_args()

    manifest = load_manifest()
    paths = fetch_all(manifest, os.path.abspath(args.cache), args.offline)

    # Stage outside the repository, so `git apply` treats paths as plain files.
    with tempfile.TemporaryDirectory(prefix="vendor-grammars-") as stage:
        log("Staging")
        package = os.path.join(stage, PACKAGE)
        core = stage_core(manifest, paths, package)
        languages = []
        for language in manifest["languages"]:
            source = manifest["sourcesByName"][language["source"]]
            languages.append(stage_language(language, source, paths[source["name"]], package, core))
            stage_queries(language, paths, manifest, stage)
        apply_patches(manifest, package)
        write_text(os.path.join(package, "Package.swift"), package_swift(languages))
        write_text(os.path.join(package, "Tests", "GrammarsTests", "Languages.swift"), languages_swift(languages))
        write_text(os.path.join(package, "Acknowledgements.md"), acknowledgements(manifest, paths, languages))

        diffs = differences(stage)
        if args.check:
            if diffs:
                log(f"The committed files do not match the manifest ({len(diffs)} differences):")
                for line in diffs[:50]:
                    log(f"  {line}")
                if len(diffs) > 50:
                    log(f"  … and {len(diffs) - 50} more")
                return 1
            log(f"The committed files match the manifest: core and {len(languages)} grammars.")
            return 0
        install(stage)
        log(f"Vendored core {manifest['sourcesByName'][manifest['core']]['tag']} and {len(languages)} grammars "
            f"({len(diffs)} files changed).")
        log(f"Next: swift test --package-path {PACKAGE}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except VendorError as error:
        print(f"error: {error}", file=sys.stderr)
        sys.exit(1)

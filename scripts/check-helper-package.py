#!/usr/bin/env python3
"""Check the built RPM's helper payload, ownership, modes and polkit binding."""

import ast
import json
from pathlib import Path
import re
import stat
import subprocess
import sys
import xml.etree.ElementTree as ET


HELPER = "/usr/libexec/ro-installer-helper"
BACKEND = "/usr/libexec/ro-installer-backend"
SESSION = "/usr/libexec/ro-installer-session"
EXPORT = "/usr/libexec/ro-installer-export"
RECORDS = "/usr/libexec/ro_installer_records.py"
GPT = "/usr/libexec/ro_installer_gpt.py"
MANUAL = "/usr/libexec/ro_installer_manual.py"
SYSTEMS = "/usr/libexec/ro_installer_systems.py"
NTFS = "/usr/libexec/ro_installer_ntfs.py"
LINUXFS = "/usr/libexec/ro_installer_linuxfs.py"
PARTITION = "/usr/libexec/ro_installer_partition.py"
SCHEMA = "/usr/libexec/ro-installer-observability.json"
# Phase 2a / F review 6: udisks leaves the installer's ro-luks-* mappers alone.
UDEV = "/usr/lib/udev/rules.d/90-ro-installer-luks.rules"
UDEV_RULE = b'SUBSYSTEM=="block", ENV{DM_NAME}=="ro-luks-*", ENV{UDISKS_IGNORE}="1"\n'
POLICY = "/usr/share/polkit-1/actions/org.roasd.installer.helper.policy"


def check_policy(raw):
    root = ET.fromstring(raw)
    actions = root.findall("action")
    if len(actions) != 1 or actions[0].get("id") != "org.roasd.installer.helper":
        raise ValueError("helper policy must contain exactly its dedicated action")
    action = actions[0]
    annotations = action.findall("annotate")
    if (len(annotations) != 1
            or annotations[0].get("key") != "org.freedesktop.policykit.exec.path"
            or annotations[0].text != HELPER):
        raise ValueError("helper policy must bind only the exact helper path")
    expected = {"allow_any": "no", "allow_inactive": "no", "allow_active": "auth_admin"}
    defaults = action.find("defaults")
    if (defaults is None or len(action.findall("defaults")) != 1 or len(defaults) != 3
            or {node.tag: node.text for node in defaults} != expected):
        raise ValueError("helper policy defaults must deny non-active callers and avoid retained authorization")


def check_luks_gate(helper, luks=False):
    """The helper's LUKS gate is the one module-level line `MANUAL_V2_LUKS = False` (True only in a build
    with the spec's ro_manual_v2_luks define); nothing else stores, declares global or names it as a string."""
    expected = f"MANUAL_V2_LUKS = {bool(luks)}".encode()
    tree = ast.parse(helper)
    stores, gate = [], None
    for node in ast.walk(tree):
        if isinstance(node, ast.Name) and node.id == "MANUAL_V2_LUKS" and not isinstance(node.ctx, ast.Load):
            stores.append(node)
        elif isinstance(node, ast.Global) and "MANUAL_V2_LUKS" in node.names:
            raise ValueError("helper must not rebind its LUKS gate")
        elif isinstance(node, ast.Constant) and isinstance(node.value, str) and "MANUAL_V2_LUKS" in node.value:
            raise ValueError("helper must not name its LUKS gate indirectly")
    for node in tree.body:
        if (isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name)
                and node.targets[0].id == "MANUAL_V2_LUKS"):
            gate = node
    if (len(stores) != 1 or gate is None or stores[0] is not gate.targets[0]
            or not isinstance(gate.value, ast.Constant) or gate.value.value is not bool(luks)
            or helper.splitlines().count(expected) != 1):
        raise ValueError("helper LUKS gate does not match the build define")


def extract_member(rpm, name):
    with subprocess.Popen(["rpm2cpio", str(rpm)], stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL) as producer:
        try:
            result = subprocess.run(
                ["cpio", "--extract", "--to-stdout", "--quiet", "." + name],
                stdin=producer.stdout, capture_output=True, check=True, timeout=60,
            )
            producer.stdout.close()
            if producer.wait(timeout=5) != 0 or not result.stdout:
                raise ValueError("RPM payload member is absent or unreadable")
            return result.stdout
        finally:
            if producer.poll() is None:
                producer.kill()
                producer.wait()


def check_package(rpm, luks=False):
    result = subprocess.run(
        ["rpm", "-qp", "--qf",
         "[%{FILENAMES}|%{FILEMODES}|%{FILEUSERNAME}|%{FILEGROUPNAME}\n]", str(rpm)],
        text=True, capture_output=True, check=True, timeout=15,
    )
    files = {}
    for line in result.stdout.splitlines():
        path, mode, user, group = line.split("|")
        if path in files:
            raise ValueError("duplicate RPM path")
        files[path] = (int(mode), user, group)
        if (path.startswith("/etc/sudoers") or path.startswith("/etc/polkit-1/rules.d/")
                or path.startswith("/usr/share/polkit-1/rules.d/")):
            raise ValueError("installer RPM must not ship sudoers or live-only allow rules")
    for path, permissions in ((HELPER, 0o755), (BACKEND, 0o755), (SESSION, 0o755), (EXPORT, 0o755), (RECORDS, 0o644), (GPT, 0o644), (MANUAL, 0o644), (SYSTEMS, 0o644), (NTFS, 0o644), (LINUXFS, 0o644), (PARTITION, 0o644), (SCHEMA, 0o644), (POLICY, 0o644), (UDEV, 0o644)):
        if path not in files:
            raise ValueError("required helper payload is missing")
        mode, user, group = files[path]
        if not stat.S_ISREG(mode) or stat.S_IMODE(mode) != permissions or (user, group) != ("root", "root"):
            raise ValueError("helper payload ownership, type or mode is incorrect")
    if "/usr/share/polkit-1/actions/org.roasd.installer.policy" in files:
        raise ValueError("obsolete root-GUI action must not be packaged")
    backend = extract_member(rpm, BACKEND)
    if not backend.startswith(b"\x7fELF"):
        raise ValueError("backend must be the compiled Dart executable")
    exporter = extract_member(rpm, EXPORT)
    if not exporter.startswith(b"#!/usr/bin/python3 -I\n"):
        raise ValueError("user exporter must use isolated Python")
    schema=json.loads(extract_member(rpm,SCHEMA))
    if schema['version'] != 1 or schema['limits']['reportBytes'] != 4096:
        raise ValueError("unexpected observability contract")
    extract_member(rpm,RECORDS)
    if not extract_member(rpm,GPT).startswith(b'#!/usr/bin/python3 -I\n'):
        raise ValueError('GPT worker must use isolated system Python')
    if not extract_member(rpm,MANUAL).startswith(b'#!/usr/bin/python3 -I\n'):
        raise ValueError('Manual worker must use isolated system Python')
    if not extract_member(rpm, SYSTEMS).startswith(b'#!/usr/bin/python3 -I\n'):
        raise ValueError('Systems worker must use isolated system Python')
    if not extract_member(rpm, NTFS).startswith(b'#!/usr/bin/python3 -I\n'):
        raise ValueError('NTFS worker must use isolated system Python')
    if not extract_member(rpm, LINUXFS).startswith(b'#!/usr/bin/python3 -I\n'):
        raise ValueError('ext4/Btrfs worker must use isolated system Python')
    if not extract_member(rpm, PARTITION).startswith(b'#!/usr/bin/python3 -I\n'):
        raise ValueError('Table writer must use isolated system Python')
    if UDEV_RULE not in extract_member(rpm, UDEV).splitlines(keepends=True):
        raise ValueError('udev rule must hide the installer LUKS mappers from udisks')
    session = extract_member(rpm, SESSION)
    if not session.startswith(b"#!/usr/bin/python3 -I\n"):
        raise ValueError("session must use isolated system Python")
    helper = extract_member(rpm, HELPER)
    policy = extract_member(rpm, POLICY)
    if not helper.startswith(b"#!/usr/bin/python3 -I\n"):
        raise ValueError("helper must use the isolated system Python interpreter")
    if re.search(rb"NOPASSWD\s*:", helper + policy):
        raise ValueError("helper payload must not introduce passwordless sudo")
    check_policy(policy)
    check_luks_gate(helper, luks)
    return {"helper": HELPER, "backend": BACKEND, "session": SESSION, "policy": POLICY,
            "ownership": {"user": "root", "group": "root"}, "ok": True}


if __name__ == "__main__":
    # --luks: the RPM was built with --define 'ro_manual_v2_luks 1' (VM test builds only).
    arguments = sys.argv[1:]
    luks = arguments[:1] == ["--luks"]
    if luks:
        arguments = arguments[1:]
    if len(arguments) != 1:
        raise SystemExit("usage: check-helper-package.py [--luks] RPM_PATH")
    print(json.dumps(check_package(Path(arguments[0]).resolve(), luks=luks)))

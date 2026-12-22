#!/usr/bin/env python3
"""The live session gets the installer icon on its desktop; nothing else does."""
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "linux/ro-installer-live-icon"
ENTRY = ROOT / "linux/ro-installer.desktop"
AUTOSTART = ROOT / "linux/ro-installer-live-icon.desktop"
LIVE = "BOOT_IMAGE=/vmlinuz quiet root=live:CDLABEL=Ro-ASD-44 rd.live.image rhgb\n"


class LiveIconTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name, "home")
        self.home.mkdir()
        self.bin = Path(temp.name, "bin")
        self.bin.mkdir()
        self.cmdline = Path(temp.name, "cmdline")

    def run_icon(self, cmdline=LIVE, desktop="Desktop"):
        """Run with stand-ins for the xdg-user-dirs tools (not in every buildroot)."""
        self.cmdline.write_text(cmdline)
        for name, body in (("xdg-user-dirs-update", "exit 0"),
                           ("xdg-user-dir", f'[ "$1" = DESKTOP ] && echo "$HOME/{desktop}"')):
            tool = self.bin / name
            tool.write_text("#!/bin/sh\n" + body + "\n")
            tool.chmod(0o755)
        env = {"HOME": str(self.home), "PATH": f"{self.bin}:/usr/bin:/bin", "LC_ALL": "C.UTF-8",
               "RO_LIVE_ICON_CMDLINE": str(self.cmdline), "RO_LIVE_ICON_SOURCE": str(ENTRY)}
        subprocess.run([str(SCRIPT)], env=env, check=True)

    def files(self):
        return sorted(str(p.relative_to(self.home)) for p in self.home.rglob("*") if p.is_file())

    def test_live_session_gets_the_translated_entry(self):
        self.run_icon()
        self.assertEqual(self.files(), ["Desktop/ro-installer.desktop"])
        icon = self.home / "Desktop/ro-installer.desktop"
        self.assertEqual(icon.read_bytes(), ENTRY.read_bytes())
        self.assertIn("Name[tr]=Ro-ASD'yi Kur", icon.read_text())
        self.assertEqual(os.stat(icon).st_mode & 0o777, 0o755)

    def test_folder_name_follows_the_language(self):
        self.run_icon(desktop="Masaüstü")
        self.assertEqual(self.files(), ["Masaüstü/ro-installer.desktop"])

    def test_second_login_keeps_one_icon(self):
        self.run_icon()
        self.run_icon()
        self.assertEqual(self.files(), ["Desktop/ro-installer.desktop"])

    def test_installed_system_gets_nothing(self):
        for cmdline in ("root=UUID=1 rhgb quiet\n", "root=UUID=1 rd.live.image=0\n", "x=rd.live.image\n"):
            self.run_icon(cmdline=cmdline)
            self.assertEqual(self.files(), [], cmdline)
            self.assertFalse((self.home / "Desktop").exists())

    def test_disabled_desktop_folder_does_not_litter_home(self):
        self.run_icon(desktop="")
        self.assertEqual(self.files(), [])

    def test_autostart_entry_and_package(self):
        self.assertIn("Exec=/usr/libexec/ro-installer-live-icon\n", AUTOSTART.read_text())
        spec = (ROOT / "ro-installer.spec").read_text()
        files = spec[spec.index("\n%files"):]
        self.assertIn("%{_libexecdir}/ro-installer-live-icon\n", files)
        self.assertIn("%{_sysconfdir}/xdg/autostart/ro-installer-live-icon.desktop\n", files)
        self.assertNotIn("/etc/skel", spec)


if __name__ == "__main__":
    unittest.main()

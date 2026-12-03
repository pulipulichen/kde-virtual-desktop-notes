"""Regression checks for the optional once-per-login desktop-name reset."""
from pathlib import Path
import os
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / "package/contents/scripts/desktop-control.sh"
MAIN_QML = ROOT / "package/contents/ui/main.qml"
SETTINGS_QML = ROOT / "package/contents/ui/configGeneral.qml"
KCONFIG = ROOT / "package/contents/config/main.xml"


class AutomaticResetTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.bin_dir = self.root / "bin"
        self.bin_dir.mkdir()
        self.runtime_dir = self.root / "runtime"
        self.runtime_dir.mkdir()
        self.log = self.root / "commands.log"
        self.env = dict(
            os.environ,
            PATH=str(self.bin_dir) + os.pathsep + os.environ["PATH"],
            TEST_DESKTOP_LOG=str(self.log),
            XDG_RUNTIME_DIR=str(self.runtime_dir),
            XDG_SESSION_ID="test-login-a",
        )
        self.mock_command(
            "dbus-send",
            'echo "$*" >> "$TEST_DESKTOP_LOG"; '
            'if [[ "$*" == *NameHasOwner* ]]; then echo "boolean true"; fi',
        )
        self.mock_command("kreadconfig5", 'echo "test-kwin-desktop-uuid"')
        self.mock_command("kwriteconfig5", 'echo "$*" >> "$TEST_DESKTOP_LOG"')
        self.mock_command("sleep", "true")

    def mock_command(self, name, body):
        path = self.bin_dir / name
        path.write_text(
            "#!/usr/bin/env bash\nset -euo pipefail\n" + body + "\n",
            encoding="utf-8",
        )
        path.chmod(0o755)

    def run_helper(self, *args, env=None):
        return subprocess.run(
            ["bash", str(HELPER), *args],
            env=self.env if env is None else env,
            text=True,
            capture_output=True,
            check=False,
        )

    def marker(self, session_id="test-login-a"):
        return self.runtime_dir / "kde-virtual-desktop-notes" / (
            f"auto-reset-{session_id}.checked"
        )

    def test_kconfig_setting_defaults_to_false(self):
        ns = {"k": "http://www.kde.org/standards/kcfg/1.0"}
        root = ET.parse(KCONFIG).getroot()
        entry = root.find("./k:group/k:entry[@name='autoResetDesktopNames']", ns)
        self.assertIsNotNone(entry)
        self.assertEqual(entry.attrib.get("type"), "Bool")
        self.assertEqual(entry.find("k:default", ns).text, "false")

    def test_settings_checkbox_is_opt_in_and_explains_next_login(self):
        qml = SETTINGS_QML.read_text(encoding="utf-8")
        self.assertIn(
            "property alias cfg_autoResetDesktopNames: autoResetDesktopNames.checked",
            qml,
        )
        self.assertRegex(
            qml,
            r'id: autoResetDesktopNames\s+text: settings\.resetText\('
            r'qsTr\("Automatically reset virtual desktop names at Plasma startup"\)'
            r'[\s\S]*?checked: false',
        )
        self.assertIn("next login session", qml)
        self.assertIn("不會立即重設名稱", qml)
        self.assertIn("不会立即重置名称", qml)
        self.assertIn("名前はすぐにはリセットされません", qml)

    def test_startup_waits_for_desktop_information_and_does_not_watch_setting_changes(self):
        qml = MAIN_QML.read_text(encoding="utf-8")
        self.assertIn("id: autoResetReadinessTimer", qml)
        self.assertIn("names.length < ids.length", qml)
        self.assertIn("autoResetStartupWaitAttempts >= 90", qml)
        self.assertIn("autoResetReadinessTimer.start()", qml)
        self.assertIn('helperCommand("auto-reset-check", args)', qml)
        self.assertIn("launchAutomaticResetCheck(false, [])", qml)
        self.assertNotIn("onAutoResetDesktopNamesChanged", qml)
        auto_source = qml.split("id: autoResetSource", 1)[1].split(
            "TaskManager.VirtualDesktopInfo", 1
        )[0]
        self.assertNotIn("plasmoid.configuration.desktopIcons", auto_source)
        self.assertNotIn("plasmoid.configuration.desktopColors", auto_source)

    def test_disabled_startup_marks_session_without_touching_kwin(self):
        result = self.run_helper("auto-reset-check", "disabled")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.marker().is_file())
        self.assertEqual(self.marker().read_text().strip(), "disabled")
        self.assertFalse(self.log.exists())

    def test_enabling_after_a_disabled_startup_does_not_reset_until_next_login(self):
        disabled = self.run_helper("auto-reset-check", "disabled")
        self.assertEqual(disabled.returncode, 0, disabled.stderr)
        enabled = self.run_helper("auto-reset-check", "enabled", "uuid-one", "1")
        self.assertEqual(enabled.returncode, 0, enabled.stderr)
        self.assertIn("already checked", enabled.stdout)
        self.assertFalse(self.log.exists())

    def test_enabled_startup_resets_names_and_only_runs_once_per_login(self):
        first = self.run_helper(
            "auto-reset-check", "enabled", "uuid-one", "1", "uuid-two", "2"
        )
        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertEqual(self.marker().read_text().strip(), "completed")
        self.assertIn("Automatic desktop-name reset completed", first.stdout)
        log = self.log.read_text().splitlines()
        self.assertTrue(any("string:Desktop 1" in line for line in log))
        self.assertTrue(any("string:Desktop 2" in line for line in log))
        self.assertTrue(any("Name_1" in line for line in log))
        self.assertTrue(any("Name_2" in line for line in log))
        second = self.run_helper(
            "auto-reset-check", "enabled", "uuid-one", "1", "uuid-two", "2"
        )
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertIn("already checked", second.stdout)
        log = self.log.read_text().splitlines()
        self.assertEqual(
            sum("org.kde.KWin.VirtualDesktopManager.setDesktopName" in line for line in log),
            2,
        )

    def test_new_login_session_gets_a_separate_marker(self):
        first = self.run_helper("auto-reset-check", "disabled")
        self.assertEqual(first.returncode, 0, first.stderr)
        next_env = dict(self.env, XDG_SESSION_ID="test-login-b")
        second = self.run_helper(
            "auto-reset-check", "enabled", "uuid-one", "1", env=next_env
        )
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertTrue(self.marker("test-login-b").is_file())
        self.assertTrue(any(
            "string:Desktop 1" in line for line in self.log.read_text().splitlines()
        ))

    def test_automatic_reset_retries_until_kwin_dbus_is_ready(self):
        count_file = self.root / "ready-count"
        self.env["TEST_READY_COUNT"] = str(count_file)
        self.mock_command(
            "dbus-send",
            'if [[ "$*" == *NameHasOwner* ]]; then '
            'count=0; [[ -f "$TEST_READY_COUNT" ]] && read -r count < "$TEST_READY_COUNT"; '
            'count=$((count + 1)); echo "$count" > "$TEST_READY_COUNT"; '
            'if (( count < 3 )); then echo "boolean false"; else echo "boolean true"; fi; '
            'else echo "$*" >> "$TEST_DESKTOP_LOG"; fi',
        )
        result = self.run_helper("auto-reset-check", "enabled", "uuid-one", "1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(count_file.read_text().strip(), "3")
        self.assertTrue(self.marker().is_file())
        self.assertTrue(any(
            "string:Desktop 1" in line for line in self.log.read_text().splitlines()
        ))

    def test_failed_automatic_reset_is_not_marked_completed(self):
        self.mock_command(
            "dbus-send",
            'if [[ "$*" == *NameHasOwner* ]]; then echo "boolean true"; exit 0; fi; '
            'echo "$*" >> "$TEST_DESKTOP_LOG"; exit 1',
        )
        result = self.run_helper("auto-reset-check", "enabled", "uuid-one", "1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("failed after 30 attempts", result.stderr)
        self.assertFalse(self.marker().exists())

    def test_invalid_enabled_request_does_not_create_a_session_marker(self):
        result = self.run_helper("auto-reset-check", "enabled")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.marker().exists())


if __name__ == "__main__":
    unittest.main()

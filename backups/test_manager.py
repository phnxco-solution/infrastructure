"""Recovery-focused tests. All files live in an isolated temporary directory.

age and rclone are real binaries; Docker boundaries are controlled test doubles.
Run: python3 -m unittest discover -s backups -p 'test_*.py' -v
"""

import argparse
import contextlib
import datetime as dt
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("backup_manager", Path(__file__).with_name("manager.py"))
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)


class AppSelectionTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="infrastructure-app-selection-", dir="/tmp")
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name).resolve()
        self.infra = self.base / "infra"
        self.storage = self.base / "volumes/demo/storage"
        self.storage.mkdir(parents=True)
        for name in ("demo", "phnx-solution"):
            app = self.infra / "apps" / name
            app.mkdir(parents=True)
            # An omitted app needs neither a valid Compose model nor storage.
            (app / "docker-compose.yml").write_text("invalid Compose; must use the test boundary\n")
        self.config = {"infrastructure_root": str(self.infra),
                       "volumes_root": str(self.base / "volumes"),
                       "backup_root": str(self.base / "backups"),
                       "apps": {"demo": {}}}
        self.model = {"services": {"web": {"environment": {"DB_HOST": "mysql", "DB_DATABASE": "demo"},
                         "volumes": [{"type": "bind", "source": str(self.storage), "target": "/app/storage"}]}}}

    def compose_config(self, argv, **kwargs):
        self.assertEqual(argv[argv.index("--project-name") + 1], "demo")
        self.assertEqual(argv[-3:], ["config", "--format", "json"])
        return json.dumps(self.model).encode()

    def test_omitted_app_is_not_resolved_or_captured(self):
        manager = m.Manager(self.config)
        manager.init_local()

        def capture(app, destination, run_id):
            self.assertEqual(app["name"], "demo")
            destination.parent.mkdir(parents=True)
            destination.write_bytes(b"synthetic encrypted archive")
            return {"file": destination.name, "sha256": m.digest(destination),
                    "size": destination.stat().st_size, "database": app["database"]}

        with patch.object(m, "run", side_effect=self.compose_config) as compose, \
                patch.object(manager, "sql", side_effect=[b"mysql\nsys\ninformation_schema\nperformance_schema\ndemo\n", b""]), \
                patch.object(manager, "capture", side_effect=capture) as captured, \
                contextlib.redirect_stdout(io.StringIO()):
            path = manager.create_set()
        self.assertEqual(compose.call_count, 1)
        self.assertEqual(captured.call_count, 1)
        self.assertEqual(set(m.read_json(path / "manifest.json")["apps"]), {"demo"})
        self.assertEqual(len(list((path / "apps").iterdir())), 1)
        self.assertFalse((self.base / "volumes/phnx-solution").exists())

    def test_app_selection_is_required_and_nonempty(self):
        for value in (None, {}, [], "demo"):
            with self.subTest(apps=value):
                config = dict(self.config)
                if value is None:
                    del config["apps"]
                else:
                    config["apps"] = value
                with patch.object(m, "run") as command, \
                        self.assertRaisesRegex(m.BackupError, "apps must be a nonempty mapping"):
                    m.Manager(config).apps()
                command.assert_not_called()

    def test_unknown_selected_app_is_rejected(self):
        config = dict(self.config, apps={"missing": {}})
        with patch.object(m, "run") as command, \
                self.assertRaisesRegex(m.BackupError, "Configuration names an app that does not exist: missing"):
            m.Manager(config).apps()
        command.assert_not_called()

    def test_invalid_selected_name_and_settings_are_rejected(self):
        for apps, message in (({"../demo": {}}, "Invalid app/database/server name"),
                              ({"demo": None}, "Invalid app settings")):
            with self.subTest(apps=apps), patch.object(m, "run") as command, \
                    self.assertRaisesRegex(m.BackupError, message):
                m.Manager(dict(self.config, apps=apps)).apps()
            command.assert_not_called()

    def test_named_volume_on_tmpfs_needs_no_backup_support(self):
        self.model["services"]["web"]["volumes"].append({"type": "volume", "source": "fpm-socket", "target": "/run/php"})
        self.model["volumes"] = {"fpm-socket": {"name": "demo_fpm-socket",
                                                "driver_opts": {"type": "tmpfs", "device": "tmpfs"}}}
        with patch.object(m, "run", side_effect=self.compose_config):
            self.assertEqual(set(m.Manager(self.config).apps()), {"demo"})

    def test_persistent_named_volume_still_needs_backup_support(self):
        self.model["services"]["web"]["volumes"].append({"type": "volume", "source": "uploads", "target": "/app/uploads"})
        self.model["volumes"] = {"uploads": {"name": "demo_uploads"}}
        with patch.object(m, "run", side_effect=self.compose_config), \
                self.assertRaisesRegex(m.BackupError, "writable named volume that needs explicit backup support"):
            m.Manager(self.config).apps()

    def test_media_folder_must_be_inside_the_storage(self):
        self.config["apps"]["demo"] = {"media": "../other-app/storage"}
        with patch.object(m, "run", side_effect=self.compose_config), \
                self.assertRaisesRegex(m.BackupError, "Unsafe relative path"):
            m.Manager(self.config).apps()

    def test_omitted_app_database_still_fails_global_coverage(self):
        manager = m.Manager(self.config)
        with patch.object(m, "run", side_effect=self.compose_config), \
                patch.object(manager, "sql", return_value=b"mysql\ndemo\nexcluded_app_db\n"), \
                self.assertRaisesRegex(m.BackupError, "Database coverage mismatch: unmapped=\\['excluded_app_db'\\]"):
            manager.database_inventory()


class FixtureManager(m.Manager):
    def __init__(self, config):
        super().__init__(config)
        self.active = ["app", "worker"]
        self.events = []
        self.fail_import = False
        self.fail_health = False
        self.fail_capture = False
        self._apps = {"demo": {"name": "demo", "database": "demo", "owner": [os.getuid(), os.getgid()],
                               "config_files": [".env", "docker-compose.yml"], "excludes": m.EXCLUDES, "media": None,
                               "services": {"app": {}, "worker": {}}, "laravel": True}}

    def database_inventory(self):
        self.events.append("inventory")

    def sql(self, query=None, *, command="mysql", arguments=(), output=None):
        self.events.append("dump" if command == "mysqldump" else "query")
        if command == "mysqldump":
            output.write(b"CREATE TABLE example (id int);\nINSERT INTO example VALUES (42);\n")
            return None
        if "SUM(" in query:
            return b"1024\n"
        if "DEFAULT_CHARACTER_SET_NAME" in query:
            return b"utf8mb4\tutf8mb4_unicode_ci\n"
        if "information_schema.ROUTINES" in query:
            return b"0\t0\n"
        raise AssertionError(query)

    def images(self, app):
        return {"app": "sha256:fixture-image", "worker": "sha256:fixture-image"}

    def capture(self, *args):
        if self.fail_capture:
            raise m.BackupError("injected capture failure")
        return super().capture(*args)

    def running_services(self, name):
        return list(self.active)

    def start_and_check(self, name, services, with_config=False, images=None):
        self.events.append("start")
        self.active = list(services)
        if self.fail_health:
            raise m.BackupError("injected health failure")

    def import_database(self, app, payload, schema):
        if self.active:
            raise AssertionError("Database changed while app was running")
        self.events.append("import")
        if self.fail_import:
            raise m.BackupError("injected import failure")
        self.imported = (payload / "database.sql").read_text()

    def notify(self, message):
        self.events.append("notification")


class BackupFixture(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="infrastructure-backup-test-")
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name).resolve()
        self.infra = self.base / "infra"
        self.storage = self.base / "volumes/demo/storage"
        self.storage.mkdir(parents=True)
        (self.storage / "uploads").mkdir()
        (self.storage / "uploads/photo.txt").write_text("original upload\n")
        (self.storage / "logs").mkdir()
        (self.storage / "logs/runtime.log").write_text("operational log\n")
        app = self.infra / "apps/demo"
        app.mkdir(parents=True)
        # Synthetic configuration outside the infrastructure workspace; never read real .env files.
        (app / ".env").write_text("DB_PASSWORD=synthetic-only\n")
        (app / "docker-compose.yml").write_text("services: {}\n")
        self.identity = self.base / "identity.txt"
        subprocess.run(["age-keygen", "-o", str(self.identity)], check=True, capture_output=True)
        recipient = subprocess.check_output(["age-keygen", "-y", str(self.identity)]).decode().strip()
        self.drive = self.base / "drive"
        self.drive.mkdir()
        self.rclone_config = self.base / "rclone.conf"
        self.rclone_config.write_text("[testdrive]\ntype = local\n")
        self.config = {"server": "test-vps", "infrastructure_root": str(self.infra),
                       "volumes_root": str(self.base / "volumes"), "backup_root": str(self.base / "backups"),
                       "drive_remote": f"testdrive:{self.drive}", "rclone_config": str(self.rclone_config),
                       "age_recipients": [recipient], "minimum_free_bytes": 0}
        self.manager = FixtureManager(self.config)
        self.manager.init_local()

    def create(self):
        with contextlib.redirect_stdout(io.StringIO()):
            return self.manager.create_set()

    def upload(self):
        with contextlib.redirect_stdout(io.StringIO()):
            self.manager.upload_pending()

    def extract(self, path, name="unpacked"):
        info = m.read_json(path / "manifest.json")
        archive = path / "apps" / info["apps"]["demo"]["file"]
        target = self.base / name
        result = self.manager.extract(archive, self.identity, target, "demo", info["run"])
        return target, result

    @contextlib.contextmanager
    def docker_stop(self):
        original = m.run
        def command(argv, **kwargs):
            if argv[0] == "docker":
                self.assertIn("stop", argv)
                self.manager.events.append("stop")
                self.manager.active = []
                return b""
            return original(argv, **kwargs)
        with patch.object(m, "run", command):
            yield


@unittest.skipUnless(shutil.which("age") and shutil.which("rclone"), "Install age and rclone for integration tests")
class BackupTests(BackupFixture):
    def test_online_backup_round_trip_has_only_app_payload(self):
        path = self.create()
        self.assertEqual(self.manager.active, ["app", "worker"])
        target, info = self.extract(path)
        self.assertEqual((target / "storage/uploads/photo.txt").read_text(), "original upload\n")
        self.assertIn("42", (target / "database.sql").read_text())
        self.assertEqual((target / "config/.env").read_text(), "DB_PASSWORD=synthetic-only\n")
        self.assertFalse((target / "storage/logs").exists())
        self.assertEqual({p.name for p in target.iterdir()}, {"database.sql", "storage", "config", "manifest.json"})
        self.assertNotIn("stop", self.manager.events)
        self.assertEqual(info["database"], "demo")

    def test_cloud_retains_all_sets_while_local_keeps_two(self):
        # Force IDs onto successive dates so sorting is independent of the random suffix.
        original_datetime = m.dt.datetime
        for day in (1, 2, 3):
            class Clock(original_datetime):
                @classmethod
                def now(cls, tz=None):
                    return original_datetime(2026, 9, day, 1, tzinfo=dt.timezone.utc).astimezone(tz)
            with patch.object(m.dt, "datetime", Clock):
                self.create()
                self.upload()
        self.assertEqual(len(self.manager.local_sets()), 2)
        self.assertEqual(len(list(self.drive.rglob("COMPLETE"))), 3)
        self.assertEqual(len(self.manager.catalog("drive")), 3)
        self.assertEqual(len(self.manager.catalog("drive", date="2026-09-01")), 1)

    def test_failed_upload_has_no_completion_marker_and_retries(self):
        self.create()
        original = self.manager.rclone
        def fail_check(*args, **kwargs):
            if args[0] == "check":
                raise m.BackupError("injected network failure")
            return original(*args, **kwargs)
        with patch.object(self.manager, "rclone", fail_check), self.assertRaises(m.BackupError):
            self.upload()
        self.assertEqual(len(self.manager.local_sets()), 1)
        self.assertEqual(list(self.drive.rglob("COMPLETE")), [])
        self.assertEqual(list(self.manager.root.rglob(".uploaded.json")), [])
        self.upload()
        self.assertEqual(len(list(self.drive.rglob("COMPLETE"))), 1)

    def test_pending_backups_are_never_pruned(self):
        for _ in range(3):
            self.create()
        self.manager.prune_local()
        self.assertEqual(len(self.manager.local_sets()), 3)

    def test_download_specific_drive_archive_then_unpack(self):
        path = self.create()
        self.upload()
        run_id = m.read_json(path / "manifest.json")["run"]
        args = argparse.Namespace(file=None, source="drive", app="demo", run=run_id)
        with self.manager.selected_archive(args) as (archive, info):
            self.manager.extract(archive, self.identity, self.base / "from-drive", "demo", info["run"])
        self.assertEqual((self.base / "from-drive/storage/uploads/photo.txt").read_text(), "original upload\n")

    def test_wrong_key_and_wrong_app_leave_no_extraction(self):
        path = self.create()
        info = m.read_json(path / "manifest.json")
        archive = path / "apps" / info["apps"]["demo"]["file"]
        wrong = self.base / "wrong-key"
        subprocess.run(["age-keygen", "-o", str(wrong)], check=True, capture_output=True)
        for identity, app in ((wrong, "demo"), (self.identity, "another-app")):
            with self.assertRaises(m.BackupError):
                self.manager.extract(archive, identity, self.base / "rejected", app)
            self.assertFalse((self.base / "rejected").exists())

    def test_corrupt_remote_archive_is_rejected(self):
        self.create()
        self.upload()
        archive = next(self.drive.rglob("*.age"))
        archive.write_bytes(b"corrupt")
        args = argparse.Namespace(file=None, source="drive", app="demo", run="latest")
        with self.assertRaises(m.BackupError), self.manager.selected_archive(args):
            self.fail("Corrupt archive must not be yielded")

    def malicious(self, member):
        tar_path = self.base / "bad.tar.gz"
        with tarfile.open(tar_path, "w:gz") as tar:
            tar.addfile(member)
        encrypted = self.base / "bad.age"
        subprocess.run(["age", "-r", self.config["age_recipients"][0], "-o", str(encrypted), str(tar_path)], check=True)
        return encrypted

    def test_path_traversal_and_symlinks_are_rejected(self):
        for kind in ("traversal", "symlink"):
            member = tarfile.TarInfo("../outside" if kind == "traversal" else "escape")
            if kind == "symlink":
                member.type = tarfile.SYMTYPE
                member.linkname = "/etc"
            archive = self.malicious(member)
            with self.assertRaises(m.BackupError):
                self.manager.extract(archive, self.identity, self.base / "rejected")
            archive.unlink()
        self.assertFalse((self.base / "rejected").exists())

    def test_storage_symlink_cannot_capture_external_data(self):
        (self.storage / "escape").symlink_to(self.infra)
        with self.assertRaises(m.BackupError):
            self.create()
        self.assertEqual(self.manager.local_sets(), [])

    def test_successful_restore_stops_writers_preserves_config_and_logs(self):
        path = self.create()
        payload, info = self.extract(path)
        (self.storage / "uploads/photo.txt").write_text("changed\n")
        (self.storage / "uploads/new.txt").write_text("after the backup\n")
        (self.infra / "apps/demo/.env").write_text("CURRENT_CONFIG=yes\n")
        with self.docker_stop(), contextlib.redirect_stdout(io.StringIO()):
            self.manager.apply_restore(self.manager.apps()["demo"], payload, info, False)
        self.assertLess(self.manager.events.index("stop"), self.manager.events.index("import"))
        self.assertLess(self.manager.events.index("import"), self.manager.events.index("start"))
        self.assertEqual(self.manager.active, ["app", "worker"])
        self.assertEqual((self.storage / "uploads/photo.txt").read_text(), "original upload\n")
        self.assertFalse((self.storage / "uploads/new.txt").exists())
        self.assertEqual((self.storage / "logs/runtime.log").read_text(), "operational log\n")
        self.assertEqual((self.infra / "apps/demo/.env").read_text(), "CURRENT_CONFIG=yes\n")
        self.assertEqual(len(list((self.manager.root / "safety").glob("*.age"))), 1)

    def test_restarting_worker_is_stopped_before_database_import(self):
        path = self.create()
        payload, info = self.extract(path)
        states = {"app": "running", "worker": "restarting"}
        original = m.run

        def command(argv, **kwargs):
            if argv[0] != "docker":
                return original(argv, **kwargs)
            if argv[1] == "inspect":
                service = argv[-1]
                status = states[service]
                return json.dumps({"State": {"Running": status == "running", "Restarting": status == "restarting",
                                              "Paused": False, "Status": status},
                                   "Config": {"Labels": {"com.docker.compose.service": service}}}).encode()
            if "ps" in argv:
                self.assertIn("--all", argv)
                return b"app\nworker\n"
            self.assertIn("stop", argv)
            self.assertEqual(set(argv[argv.index("stop") + 1:]), {"app", "worker"})
            states.update(app="exited", worker="exited")
            self.manager.active = []
            self.manager.events.append("stop")
            return b""

        with patch.object(self.manager, "running_services", m.Manager.running_services.__get__(self.manager)), \
                patch.object(m, "run", command), contextlib.redirect_stdout(io.StringIO()):
            self.manager.apply_restore(self.manager.apps()["demo"], payload, info, False)
        self.assertLess(self.manager.events.index("stop"), self.manager.events.index("import"))
        self.assertEqual(self.manager.active, ["app", "worker"])

    def test_paused_container_refuses_restore_before_stopping_or_writing(self):
        path = self.create()
        payload, info = self.extract(path)

        def command(argv, **kwargs):
            if "ps" in argv:
                return b"paused-app\n"
            self.assertEqual(argv[1], "inspect")
            return json.dumps({"State": {"Running": True, "Paused": True, "Status": "paused"}}).encode()

        with patch.object(self.manager, "running_services", m.Manager.running_services.__get__(self.manager)), \
                patch.object(m, "run", command), self.assertRaisesRegex(m.BackupError, "paused/removing"):
            self.manager.apply_restore(self.manager.apps()["demo"], payload, info, False)
        self.assertNotIn("stop", self.manager.events)
        self.assertNotIn("import", self.manager.events)
        self.assertEqual(list((self.manager.root / "safety").iterdir()), [])

    def test_failed_database_import_leaves_app_stopped_with_safety_archive(self):
        path = self.create()
        payload, info = self.extract(path)
        self.manager.fail_import = True
        with self.docker_stop(), contextlib.redirect_stdout(io.StringIO()), self.assertRaises(m.BackupError):
            self.manager.apply_restore(self.manager.apps()["demo"], payload, info, False)
        self.assertEqual(self.manager.active, [])
        self.assertNotIn("start", self.manager.events)
        self.assertEqual(len(list((self.manager.root / "safety").glob("*.age"))), 1)
        state = m.read_json(next((self.manager.root / "safety").glob("*.json")))
        self.assertEqual(state["phase"], "failed-after-write")

    def test_failed_safety_backup_resumes_unchanged_app(self):
        path = self.create()
        payload, info = self.extract(path)
        self.manager.fail_capture = True
        with self.docker_stop(), contextlib.redirect_stdout(io.StringIO()), self.assertRaises(m.BackupError):
            self.manager.apply_restore(self.manager.apps()["demo"], payload, info, False)
        self.assertEqual(self.manager.active, ["app", "worker"])
        self.assertNotIn("import", self.manager.events)

    def test_failed_health_check_stops_app_again(self):
        path = self.create()
        payload, info = self.extract(path)
        self.manager.fail_health = True
        with self.docker_stop(), contextlib.redirect_stdout(io.StringIO()), self.assertRaises(m.BackupError):
            self.manager.apply_restore(self.manager.apps()["demo"], payload, info, False)
        self.assertEqual(self.manager.active, [])

    def test_previously_stopped_services_stay_stopped(self):
        path = self.create()
        payload, info = self.extract(path)
        self.manager.active = ["app"]
        with self.docker_stop(), contextlib.redirect_stdout(io.StringIO()):
            self.manager.apply_restore(self.manager.apps()["demo"], payload, info, False)
        self.assertEqual(self.manager.active, ["app"])

    def test_lock_prevents_overlapping_operations(self):
        with self.manager.locked():
            with self.assertRaises(m.BackupError), self.manager.locked():
                self.fail("Lock should reject concurrent operation")

    def test_low_disk_space_stops_capture_before_dump(self):
        self.manager.reserve = 10**20
        with self.assertRaises(m.BackupError):
            self.create()
        self.assertNotIn("dump", self.manager.events)

    def test_drive_quota_alert_counts_other_google_storage(self):
        checksum = "a" * 64
        m.write_json(self.manager.root / "state/last-upload.json", {
            "created_at": dt.datetime.now(dt.timezone.utc).isoformat(),
            "remote": self.manager.remote_path("2026/09/06/test-run"), "sha256": checksum})
        for quota in ({"total": 100, "used": 20, "other": 70, "free": 10},
                      {"total": 100, "used": 20, "other": 70}):
            with self.subTest(quota=quota), patch.object(
                    self.manager, "rclone", side_effect=[checksum.encode(), json.dumps(quota).encode()]), \
                    patch.object(self.manager, "notify") as notify:
                with self.assertRaises(m.BackupError):
                    self.manager.health()
                notify.assert_called_once_with(
                    "Google Drive is at least 80% full; no files will be deleted automatically")

    def test_restore_preserves_private_storage_directory_modes(self):
        os.chmod(self.storage / "uploads", 0o700)
        path = self.create()
        payload, info = self.extract(path)
        with self.docker_stop(), contextlib.redirect_stdout(io.StringIO()):
            self.manager.apply_restore(self.manager.apps()["demo"], payload, info, False)
        self.assertEqual((self.storage / "uploads").stat().st_mode & 0o777, 0o700)

    def test_public_and_private_directory_modes_survive_cli_umask(self):
        os.chmod(self.storage, 0o755)
        os.chmod(self.storage / "uploads", 0o755)
        (self.storage / "private").mkdir(mode=0o700)
        previous_umask = os.umask(0o077)
        try:
            path = self.create()
            payload, info = self.extract(path)
            self.assertEqual(info["directories"]["storage"], 0o755)
            self.assertEqual(info["directories"]["storage/uploads"], 0o755)
            self.assertEqual(info["directories"]["storage/private"], 0o700)
            with self.docker_stop(), contextlib.redirect_stdout(io.StringIO()):
                self.manager.apply_restore(self.manager.apps()["demo"], payload, info, False)
        finally:
            os.umask(previous_umask)
        self.assertEqual(self.storage.stat().st_mode & 0o777, 0o755)
        self.assertEqual((self.storage / "uploads").stat().st_mode & 0o777, 0o755)
        self.assertEqual((self.storage / "private").stat().st_mode & 0o777, 0o700)

    def test_with_config_is_explicit_and_restores_only_app_configuration(self):
        path = self.create()
        payload, info = self.extract(path)
        (self.infra / "apps/demo/.env").write_text("CURRENT_CONFIG=yes\n")
        with self.docker_stop(), contextlib.redirect_stdout(io.StringIO()):
            self.manager.apply_restore(self.manager.apps()["demo"], payload, info, True)
        self.assertEqual((self.infra / "apps/demo/.env").read_text(), "DB_PASSWORD=synthetic-only\n")
        self.assertEqual((self.infra / "apps/demo/.env").stat().st_mode & 0o777, 0o600)

    def test_config_restore_rejects_database_mount_and_image_drift(self):
        path = self.create()
        payload, info = self.extract(path)
        base = {"name": "demo", "services": {"app": {"image": "example:latest",
                "environment": {"DB_HOST": "mysql", "DB_DATABASE": "demo"},
                "volumes": [{"type": "bind", "source": str(self.storage), "target": "/app/storage"}]}}}
        for change in ("database", "mount", "image", "service"):
            with self.subTest(change=change):
                proposed = json.loads(json.dumps(base))
                if change == "database":
                    proposed["services"]["app"]["environment"]["DB_DATABASE"] = "another_app"
                elif change == "mount":
                    proposed["services"]["app"]["volumes"][0]["source"] = "/opt/volumes/apps/another-app/storage"
                elif change == "service":
                    proposed["services"]["unexpected-worker"] = {"image": "example:latest"}
                responses = [json.dumps(base).encode(), json.dumps(proposed).encode()]
                if change == "image":
                    responses.append(b"sha256:unexpected-new-image\n")
                with patch.object(m, "run", side_effect=responses), self.assertRaises(m.BackupError):
                    self.manager.validate_config_restore(self.manager.apps()["demo"], payload,
                                                         {"app": "sha256:fixture-image"})
                self.assertNotIn("stop", self.manager.events)
                self.assertNotIn("import", self.manager.events)

    def test_config_restore_keeps_project_and_pins_verified_image(self):
        path = self.create()
        payload, info = self.extract(path)
        model = {"name": "demo", "services": {"app": {"image": "example:latest",
                 "environment": {"DB_HOST": "mysql", "DB_DATABASE": "demo", "APP_DEBUG": "false"}}}}
        proposed = json.loads(json.dumps(model))
        proposed["services"]["app"]["environment"]["APP_DEBUG"] = "true"

        def command(argv, **kwargs):
            if argv[1] == "image":
                return b"sha256:fixture-image\n"
            if argv[1] == "inspect":
                return b'{"Running":true,"Health":{"Status":"healthy"}}'
            self.assertEqual(argv[argv.index("--project-name") + 1], "demo")
            if "config" in argv:
                return json.dumps(model if str(self.infra / "apps/demo") in argv else proposed).encode()
            if "up" in argv:
                override = Path(argv[argv.index("up") - 1])
                self.assertEqual(m.read_json(override)["services"]["app"]["image"], "sha256:fixture-image")
                self.assertIn("--no-deps", argv)
                return b""
            if "ps" in argv:
                return b"fixture-container\n"
            self.fail(f"Unexpected Docker operation: {argv[1]}")

        with patch.object(m, "run", command):
            images = self.manager.validate_config_restore(self.manager.apps()["demo"], payload,
                                                         {"app": "sha256:fixture-image"})
            m.Manager.start_and_check(self.manager, "demo", ["app"], True, images)

    def test_verify_only_does_not_stop_or_replace_data(self):
        self.create()
        args = argparse.Namespace(app="demo", file=None, source="local", run="latest",
                                  identity=str(self.identity), allow_image_mismatch=False,
                                  with_config=False, verify_only=True)
        with contextlib.redirect_stdout(io.StringIO()):
            self.manager.restore(args)
        self.assertNotIn("stop", self.manager.events)
        self.assertNotIn("import", self.manager.events)
        self.assertEqual(list((self.manager.root / "safety").iterdir()), [])

    def test_image_mismatch_is_rejected_before_stopping_app(self):
        self.create()
        args = argparse.Namespace(app="demo", file=None, source="local", run="latest",
                                  identity=str(self.identity), allow_image_mismatch=False,
                                  with_config=False, verify_only=True)
        with patch.object(self.manager, "images", return_value={"app": "changed"}), self.assertRaises(m.BackupError):
            self.manager.restore(args)
        self.assertNotIn("stop", self.manager.events)

    def test_live_restore_requires_typed_confirmation(self):
        self.create()
        args = argparse.Namespace(app="demo", file=None, source="local", run="latest",
                                  identity=str(self.identity), allow_image_mismatch=False,
                                  with_config=False, verify_only=False)
        with patch.object(m.sys.stdin, "isatty", return_value=True), patch("builtins.input", return_value="no"), \
                contextlib.redirect_stdout(io.StringIO()), self.assertRaises(m.BackupError):
            self.manager.restore(args)
        self.assertNotIn("stop", self.manager.events)

    def test_definer_rewrite_does_not_modify_insert_data(self):
        samples = [b"CREATE DEFINER=`root`@`localhost` PROCEDURE p() SELECT 1;\n",
                   b"/*!50013 DEFINER=`root`@`%` SQL SECURITY DEFINER */\n",
                   b"/*!50003 CREATE*/ /*!50017 DEFINER=`root`@`%`*/ /*!50003 TRIGGER t ... */\n"]
        for line in samples:
            self.assertNotIn(b"`root`@", m.DEFINER.sub(rb"\1", line))
        data = b"INSERT INTO sample VALUES ('DEFINER=`root`@`localhost`');\n"
        self.assertEqual(m.DEFINER.sub(rb"\1", data), data)

    def test_immutable_upload_never_overwrites_existing_remote_archive(self):
        path = self.create()
        self.upload()
        remote_archive = next(self.drive.rglob("*.age"))
        remote_archive.write_bytes(b"existing conflicting archive")
        (path / ".uploaded.json").unlink()
        with self.assertRaises(m.BackupError):
            self.upload()
        self.assertEqual(remote_archive.read_bytes(), b"existing conflicting archive")

    def test_prune_refuses_to_remove_local_archive_if_remote_was_lost(self):
        for _ in range(3):
            self.create()
            # Prevent cleanup until all three have been uploaded.
            with patch.object(self.manager, "prune_local"):
                self.upload()
        oldest = self.manager.local_sets()[-1].parent
        info = m.read_json(oldest / "manifest.json")
        (self.drive / "test-vps" / info["path"] / "apps" / info["apps"]["demo"]["file"]).unlink()
        with self.assertRaises(m.BackupError):
            self.manager.prune_local()
        self.assertTrue(oldest.exists())


@unittest.skipUnless(shutil.which("age") and shutil.which("rclone"), "Install age and rclone for integration tests")
class MediaTests(BackupFixture):
    def setUp(self):
        super().setUp()
        self.config["apps"] = {"demo": {"media": "app/media"}}
        app = self.manager.apps()["demo"]
        app["media"] = "app/media"
        app["excludes"] = m.EXCLUDES + ["app/tmp", "app/media/sites/*/export"]
        self.media = self.storage / "app/media"
        self.copies = self.drive / "test-vps-media/demo"
        self.write("sites/1/media/a/original.heic", "photo a")
        self.write("sites/1/media/b/video.mp4", "video b")
        self.write("sites/1/export/site.zip", "packed site")

    def write(self, name, content, mtime=1_700_000_000):
        path = self.media / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)
        os.utime(path, (mtime, mtime))
        return path

    def copy_media(self):
        with contextlib.redirect_stdout(io.StringIO()):
            self.manager.upload_media()

    def on_drive(self):
        return {p.relative_to(self.copies).as_posix() for p in self.copies.rglob("*") if p.is_file()}

    def restore(self, answer="RESTORE demo", **changes):
        args = argparse.Namespace(**{"app": "demo", "file": None, "source": "local", "run": "latest",
                                     "identity": str(self.identity), "allow_image_mismatch": False,
                                     "with_config": False, "verify_only": False} | changes)
        output = io.StringIO()
        with patch.object(m.sys.stdin, "isatty", return_value=True), patch("builtins.input", return_value=answer), \
                self.docker_stop(), contextlib.redirect_stdout(output):
            self.manager.restore(args)
        return output.getvalue()

    def test_archive_lists_the_media_files_without_holding_them(self):
        needed = []
        with patch.object(m, "space", side_effect=lambda path, size, reserve: needed.append(size)):
            path = self.create()
        target, info = self.extract(path)
        self.assertEqual(info["media"], {"path": "app/media", "files": {
            "sites/1/media/a/original.heic": {"size": 7, "mtime": 1_700_000_000},
            "sites/1/media/b/video.mp4": {"size": 7, "mtime": 1_700_000_000}}})
        self.assertFalse((target / "storage/app/media").exists())
        self.assertEqual((target / "storage/uploads/photo.txt").read_text(), "original upload\n")
        # The database estimate and the one upload that is not media.
        self.assertEqual(needed, [2 * len("original upload\n") + 4 * 1024])

    def test_only_new_and_changed_files_are_copied_and_no_copy_is_lost(self):
        self.create()
        self.copy_media()
        first = {"sites/1/media/a/original.heic.1700000000.age", "sites/1/media/b/video.mp4.1700000000.age"}
        self.assertEqual(self.on_drive(), first)
        self.assertNotIn(b"photo a", (self.copies / "sites/1/media/a/original.heic.1700000000.age").read_bytes())
        before = {name: (self.copies / name).read_bytes() for name in first}

        self.write("sites/1/media/b/video.mp4", "cut video b", 1_700_000_100)
        self.write("sites/1/media/c/original.jpg", "photo c")
        shutil.rmtree(self.media / "sites/1/media/a")
        self.create()
        with patch.object(self.manager, "encrypt_media", wraps=self.manager.encrypt_media) as encrypted:
            self.copy_media()
        self.assertEqual(encrypted.call_count, 2)
        self.assertEqual(self.on_drive(), first | {"sites/1/media/b/video.mp4.1700000100.age",
                                                   "sites/1/media/c/original.jpg.1700000000.age"})
        self.assertEqual({name: (self.copies / name).read_bytes() for name in first}, before)

    def test_small_batches_copy_everything(self):
        self.create()
        with patch.object(m, "MEDIA_BATCH", 1):
            self.copy_media()
        self.assertEqual(len(self.on_drive()), 2)
        shutil.rmtree(self.media / "sites")
        with patch.object(m, "MEDIA_BATCH", 1):
            self.restore()
        self.assertEqual((self.media / "sites/1/media/b/video.mp4").read_text(), "video b")

    def test_media_is_copied_once_per_backup_and_retried_after_a_failure(self):
        self.create()
        original = self.manager.rclone

        def fail_copy(*args, **kwargs):
            if args[0] == "copy":
                raise m.BackupError("injected network failure")
            return original(*args, **kwargs)
        with patch.object(self.manager, "rclone", fail_copy), self.assertRaises(m.BackupError):
            self.copy_media()
        self.assertFalse((self.manager.root / "state/media-demo.json").exists())
        self.assertEqual(list((self.manager.root / "staging").iterdir()), [])
        self.copy_media()
        self.assertEqual(len(self.on_drive()), 2)
        with patch.object(self.manager, "rclone") as command:
            self.copy_media()
        command.assert_not_called()

    def test_file_that_changes_or_goes_away_meanwhile_is_left_for_the_next_run(self):
        self.create()
        original = m.run

        def command(argv, **kwargs):
            if kwargs.get("source"):
                self.write("sites/1/media/a/original.heic", "photo a, longer")
            return original(argv, **kwargs)
        # The space check comes after the folder is listed and before the first file is opened.
        with patch.object(m, "space", side_effect=lambda *_: (self.media / "sites/1/media/b/video.mp4").unlink()), \
                patch.object(m, "run", command):
            self.copy_media()
        self.assertEqual(self.on_drive(), set())
        self.create()
        self.copy_media()
        self.assertEqual(self.on_drive(), {"sites/1/media/a/original.heic.1700000000.age"})

    def test_symlink_in_the_media_folder_is_rejected(self):
        self.create()
        (self.media / "sites/1/media/a/secret.webp").symlink_to(self.infra / "apps/demo/.env")
        with self.assertRaisesRegex(m.BackupError, "cannot be backed up"):
            self.copy_media()
        self.assertEqual(self.on_drive(), set())

    def test_restore_keeps_media_in_place_and_downloads_only_what_is_missing(self):
        self.create()
        self.copy_media()
        kept = (self.media / "sites/1/media/a/original.heic").stat().st_ino
        shutil.rmtree(self.media / "sites/1/media/b")
        self.write("sites/1/media/new/original.jpg", "after the backup")
        output = self.restore()
        self.assertIn("1 already on this server, 1 to download from Drive, 0 in neither place", output)
        self.assertEqual((self.media / "sites/1/media/a/original.heic").stat().st_ino, kept)
        video = self.media / "sites/1/media/b/video.mp4"
        self.assertEqual(video.read_text(), "video b")
        self.assertEqual((int(video.stat().st_mtime), video.stat().st_mode & 0o777, video.parent.stat().st_mode & 0o777),
                         (1_700_000_000, 0o600, 0o700))
        self.assertEqual((self.media / "sites/1/media/new/original.jpg").read_text(), "after the backup")
        self.assertEqual((self.storage / "uploads/photo.txt").read_text(), "original upload\n")
        self.assertEqual([p.name for p in self.storage.parent.iterdir()], ["storage"])
        # What came back is what was there: nothing is copied or downloaded again.
        self.create()
        before = self.on_drive()
        self.copy_media()
        self.assertEqual(self.on_drive() - before, {"sites/1/media/new/original.jpg.1700000000.age"})
        self.assertIn("0 to download from Drive", self.restore(verify_only=True))

    def test_restore_brings_back_the_version_the_backup_knew(self):
        self.create()
        self.copy_media()
        self.write("sites/1/media/a/original.heic", "damaged", 1_700_000_500)
        self.restore()
        self.assertEqual((self.media / "sites/1/media/a/original.heic").read_text(), "photo a")

    def test_restore_on_a_server_without_the_media_folder(self):
        self.create()
        self.copy_media()
        shutil.rmtree(self.storage / "app")
        self.restore()
        self.assertEqual((self.media / "sites/1/media/a/original.heic").read_text(), "photo a")

    def test_failed_download_leaves_the_app_running_and_its_media_alone(self):
        self.create()
        self.copy_media()
        shutil.rmtree(self.media / "sites/1/media/b")
        next(self.copies.rglob("video.mp4.*")).write_bytes(b"corrupt")
        with self.assertRaises(m.BackupError):
            self.restore()
        self.assertNotIn("stop", self.manager.events)
        self.assertFalse((self.media / "sites/1/media/b").exists())
        self.assertEqual([p.name for p in self.storage.parent.iterdir()], ["storage"])

    def test_verify_only_reports_media_that_is_nowhere(self):
        self.create()
        shutil.rmtree(self.media / "sites/1/media/a")
        output = self.restore(verify_only=True)
        self.assertIn("1 already on this server, 0 to download from Drive, 1 in neither place", output)
        self.assertIn("in neither place: sites/1/media/a/original.heic", output)
        self.assertNotIn("stop", self.manager.events)

    def test_failed_restore_keeps_every_media_file(self):
        self.create()
        self.copy_media()
        for failure in ("fail_import", "fail_health"):
            with self.subTest(failure=failure):
                setattr(self.manager, failure, True)
                with self.assertRaises(m.BackupError):
                    self.restore()
                setattr(self.manager, failure, False)
                self.assertEqual((self.media / "sites/1/media/a/original.heic").read_text(), "photo a")

    def test_restore_refuses_an_archive_with_another_media_folder(self):
        self.create()
        self.manager.apps()["demo"]["media"] = None
        with self.assertRaisesRegex(m.BackupError, "different media folders"):
            self.restore()
        self.assertNotIn("stop", self.manager.events)
        self.assertTrue((self.media / "sites/1/media/a/original.heic").exists())

    def test_media_list_cannot_point_outside_the_media_folder(self):
        for path in ("../../../outside", "/etc/passwd", "a\nb"):
            with self.subTest(path=path), self.assertRaises(m.BackupError):
                self.manager.missing_media(self.manager.apps()["demo"], {
                    "media": {"path": "app/media", "files": {path: {"size": 1, "mtime": 1}}}})

    def test_health_reports_media_that_is_not_copied(self):
        now = dt.datetime.now(dt.timezone.utc)
        checksum = "a" * 64
        m.write_json(self.manager.root / "state/last-upload.json", {
            "created_at": now.isoformat(), "remote": self.manager.remote_path("2026/09/06/test-run"), "sha256": checksum})
        receipt = self.manager.root / "state/media-demo.json"
        for age, alerts in ((None, ["No Drive copy of the media files of demo has been recorded"]),
                            (27, ["The Drive copy of the media files of demo is older than 26 hours"]), (1, [])):
            with self.subTest(age=age), patch.object(self.manager, "rclone", side_effect=[checksum.encode(), b"{}"]), \
                    patch.object(self.manager, "notify") as notify, contextlib.redirect_stdout(io.StringIO()):
                if age is not None:
                    m.write_json(receipt, {"created_at": (now - dt.timedelta(hours=age)).isoformat()})
                with self.assertRaises(m.BackupError) if alerts else contextlib.nullcontext():
                    self.manager.health()
                self.assertEqual([call.args[0] for call in notify.call_args_list], alerts)


if __name__ == "__main__":
    unittest.main()

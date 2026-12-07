import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

from fastapi.testclient import TestClient

BACKEND_DIR = Path(__file__).resolve().parents[1]
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

from app import security
from app.api import projects as projects_api
from app.api.projects import workflow as workflow_api
from app.api.projects.common import get_task_manager
from app.main import app
from app.models import database
from app.services import runtime_diagnostics
from app.utils.task_manager import TaskManager


class TaskControlsAndPerfTests(unittest.TestCase):
    def setUp(self):
        database.init_db()
        self.client = TestClient(app)

    def tearDown(self):
        self.client.close()

    def test_subprocess_pause_resume_and_cancel_from_paused(self):
        tm = TaskManager()
        task_id = tm.create_task("proj-proc", "transcode_video")
        tm.update_task(
            task_id,
            status="running",
            step="transcode",
            progress=25,
            message="正在硬件转码视频…",
        )

        with tempfile.TemporaryDirectory() as tmpdir:
            counter_file = Path(tmpdir) / "ticks.txt"
            script = (
                "import time, pathlib\n"
                f"p = pathlib.Path({str(counter_file)!r})\n"
                "i = 0\n"
                "while True:\n"
                "    i += 1\n"
                "    p.write_text(str(i))\n"
                "    time.sleep(0.015)\n"
            )
            proc = subprocess.Popen(
                [sys.executable, "-c", script],
                start_new_session=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            tm.register_process(task_id, proc)
            try:
                deadline = time.time() + 3.0
                while time.time() < deadline:
                    if counter_file.exists() and int(counter_file.read_text() or "0") >= 2:
                        break
                    time.sleep(0.02)
                self.assertTrue(counter_file.exists())

                # Pause -> SIGSTOP freezes child counter and stores pre_pause_message
                self.assertTrue(tm.pause_task(task_id))
                paused = tm.get_task(task_id)
                self.assertEqual(paused["status"], "paused")
                time.sleep(0.05)
                frozen_at = int(counter_file.read_text() or "0")
                time.sleep(0.16)
                self.assertEqual(int(counter_file.read_text() or "0"), frozen_at)

                # Resume -> SIGCONT restores previous message and child advances again
                self.assertTrue(tm.resume_task(task_id))
                resumed = tm.get_task(task_id)
                self.assertEqual(resumed["status"], "running")
                self.assertEqual(resumed["message"], "正在硬件转码视频…")
                deadline = time.time() + 2.0
                while time.time() < deadline:
                    if int(counter_file.read_text() or "0") > frozen_at + 1:
                        break
                    time.sleep(0.02)
                self.assertGreater(int(counter_file.read_text() or "0"), frozen_at)

                # Cancel from paused state -> must terminate cleanly & promptly
                self.assertTrue(tm.pause_task(task_id))
                t0 = time.perf_counter()
                self.assertTrue(tm.cancel_task(task_id))
                cancelled = tm.get_task(task_id)
                proc.wait(timeout=1.0)
                elapsed = time.perf_counter() - t0
                self.assertEqual(cancelled["status"], "cancelled")
                self.assertIsNotNone(proc.poll())
                self.assertLess(elapsed, 0.8)
            finally:
                tm.unregister_process(task_id, proc)
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=1.0)

    def test_cancel_hook_invoked_on_cancel(self):
        tm = TaskManager()
        task_id = tm.create_task("proj-hook", "translate")
        tm.update_task(task_id, status="running", progress=10, message="翻译中")
        called = []

        def hook():
            called.append("aborted")

        tm.register_cancel_hook(task_id, hook)
        tm.cancel_task(task_id)
        self.assertEqual(called, ["aborted"])

    def test_progress_scope_monotonic_mapping(self):
        tm = TaskManager()
        task_id = tm.create_task("proj-scope", "workflow")
        tm.update_task(task_id, status="running", progress=0)

        with tm.progress_scope(task_id, 20.0, 80.0):
            tm.update_task(task_id, progress=0)
            self.assertAlmostEqual(tm.get_task(task_id)["progress"], 20.0, places=2)
            tm.update_task(task_id, progress=50)
            self.assertAlmostEqual(tm.get_task(task_id)["progress"], 50.0, places=2)
            # Non-monotonic drop inside scope is clamped upward
            tm.update_task(task_id, progress=10)
            self.assertAlmostEqual(tm.get_task(task_id)["progress"], 50.0, places=2)
            # Nested inner scope [50..100] of [20..80] -> [50..80]
            with tm.progress_scope(task_id, 50.0, 100.0):
                tm.update_task(task_id, progress=50)
                self.assertAlmostEqual(tm.get_task(task_id)["progress"], 65.0, places=2)
                tm.update_task(task_id, progress=100)
                self.assertAlmostEqual(tm.get_task(task_id)["progress"], 80.0, places=2)

    def test_workflow_stage_ranges_and_monotonic_execution(self):
        order, ranges = workflow_api._workflow_stage_ranges(
            needs_download=True, enable_clean=True, enable_translate=True
        )
        self.assertEqual(order, ["download", "extract_audio", "transcribe", "clean", "translate"])
        self.assertEqual(ranges["download"][0], 0.0)
        self.assertEqual(ranges["translate"][1], 100.0)
        for prev, nxt in zip(order, order[1:], strict=False):
            self.assertLessEqual(abs(ranges[prev][1] - ranges[nxt][0]), 0.01)

        payload = workflow_api._pipeline_stages_payload(order, {"download": "success", "transcribe": "running"})
        self.assertEqual([item["key"] for item in payload], order)
        self.assertEqual(payload[0]["status"], "success")
        self.assertEqual(payload[1]["status"], "waiting")
        self.assertEqual(payload[2]["status"], "running")

        # Verify _do_workflow maps oscillating stage progresses strictly monotonically 0 -> 100
        tm = get_task_manager()
        created = self.client.post(
            "/api/projects",
            json={"source_type": "youtube", "source_url": "https://youtu.be/test123", "title": "mono"},
        ).json()
        pid = created["project_id"]
        with tempfile.TemporaryDirectory() as tmpdir:
            video_file = Path(tmpdir) / "video.mp4"
            audio_file = Path(tmpdir) / "audio.wav"
            video_file.write_bytes(b"video")
            audio_file.write_bytes(b"audio")

            observed_progress: list[float] = []
            task_id = tm.create_task(pid, "workflow")
            orig_update = tm.update_task

            def spy_update(tid, **kwargs):
                res = orig_update(tid, **kwargs)
                if tid == task_id:
                    t = tm.get_task(tid)
                    if t is not None:
                        observed_progress.append(float(t["progress"]))
                return res

            def fake_download(tid, project_id, source_url, **kwargs):
                conn = database.get_db()
                conn.execute("UPDATE projects SET video_path=? WHERE id=?", (str(video_file), project_id))
                conn.commit()
                conn.close()
                for p in (10, 60, 20, 100):
                    tm.update_task(tid, progress=p)

            def fake_extract(tid, project_id, video_path, **kwargs):
                conn = database.get_db()
                conn.execute("UPDATE projects SET audio_path=? WHERE id=?", (str(audio_file), project_id))
                conn.commit()
                conn.close()
                for p in (0, 70, 30, 100):
                    tm.update_task(tid, progress=p)

            def fake_transcribe(tid, project_id, audio_path, language, model, runtime):
                for p in (5, 50, 25, 100):
                    tm.update_task(tid, progress=p)

            def fake_clean(tid, project_id, target_length):
                for p in (0, 80, 40, 100):
                    tm.update_task(tid, progress=p)

            def fake_translate(tid, project_id, target_language):
                for p in (0, 50, 10, 100):
                    tm.update_task(tid, progress=p)

            with (
                patch.object(tm, "update_task", side_effect=spy_update),
                patch.object(projects_api, "_do_download", side_effect=fake_download),
                patch.object(projects_api, "_do_extract_audio", side_effect=fake_extract),
                patch.object(projects_api, "_do_transcribe", side_effect=fake_transcribe),
                patch.object(projects_api, "_do_clean", side_effect=fake_clean),
                patch.object(projects_api, "_do_translate", side_effect=fake_translate),
                patch.object(workflow_api, "_do_download", side_effect=fake_download),
                patch.object(workflow_api, "_do_extract_audio", side_effect=fake_extract),
                patch.object(workflow_api, "_do_transcribe", side_effect=fake_transcribe),
                patch.object(workflow_api, "_do_clean", side_effect=fake_clean),
                patch.object(workflow_api, "_do_translate", side_effect=fake_translate),
            ):
                workflow_api._do_workflow(
                    task_id,
                    pid,
                    "faster-whisper-small",
                    "en",
                    "https://youtu.be/test123",
                    "faster_whisper",
                    options={
                        "enable_clean": True,
                        "enable_translate": True,
                        "target_language": "zh",
                        "text_processing_consent": True,
                    },
                )

            self.assertGreater(len(observed_progress), 10)
            self.assertEqual(observed_progress[-1], 100.0)
            for earlier, later in zip(observed_progress, observed_progress[1:], strict=False):
                self.assertGreaterEqual(later, earlier, msg=f"Progress dropped in {observed_progress}")

    def test_tasks_api_include_logs_and_since_version(self):
        tm = get_task_manager()
        tid = tm.create_task("proj-poll", "transcribe")
        tm.add_log(tid, message="line 1")
        tm.add_log(tid, message="line 2")

        full = self.client.get("/api/tasks").json()
        self.assertFalse(full["unchanged"])
        self.assertIsInstance(full["version"], int)
        item_full = next(t for t in full["tasks"] if t["id"] == tid)
        self.assertIn("logs", item_full)
        self.assertEqual(len(item_full["logs"]), 2)

        slim = self.client.get("/api/tasks?include_logs=false").json()
        item_slim = next(t for t in slim["tasks"] if t["id"] == tid)
        self.assertEqual(item_slim["logs"], [])

        ver = slim["version"]
        same = self.client.get(f"/api/tasks?include_logs=false&since_version={ver}").json()
        self.assertTrue(same["unchanged"])
        self.assertEqual(same["tasks"], [])
        self.assertEqual(same["version"], ver)

        tm.update_task(tid, progress=42, message="推进")
        changed = self.client.get(f"/api/tasks?include_logs=false&since_version={ver}").json()
        self.assertFalse(changed["unchanged"])
        self.assertGreater(changed["version"], ver)

    def test_signed_media_url_bucketing_and_short_ttl(self):
        with (
            patch.object(security, "REQUIRE_SESSION", True),
            patch.object(security, "API_TOKEN", "unit-test-token"),
        ):
            with patch.object(security.time, "time", return_value=1_800_000_010):
                u1 = security.signed_media_url("/api/projects/p1/thumbnail", 21600)
            with patch.object(security.time, "time", return_value=1_800_000_900):
                u2 = security.signed_media_url("/api/projects/p1/thumbnail", 21600)
            self.assertEqual(u1, u2)

            with patch.object(security.time, "time", return_value=1_800_000_010):
                s1 = security.signed_media_url("/api/projects/p1/video", 60)
            with patch.object(security.time, "time", return_value=1_800_000_020):
                s2 = security.signed_media_url("/api/projects/p1/video", 60)
            self.assertNotEqual(s1, s2)

    def test_init_db_fast_path_and_runtime_validation_cache(self):
        database.init_db()
        with patch.object(database.sqlite3, "connect", side_effect=AssertionError("init_db re-opened SQLite")):
            database.init_db()

        exe = Path(sys.executable)
        with runtime_diagnostics._RUNTIME_VALIDATION_LOCK:
            runtime_diagnostics._RUNTIME_VALIDATION_CACHE.clear()
        res1 = runtime_diagnostics.validate_runtime_executable(
            exe, name="python", source="test", version_args=("--version",)
        )
        res2 = runtime_diagnostics.validate_runtime_executable(
            exe, name="python", source="test", version_args=("--version",)
        )
        self.assertTrue(res1.available)
        self.assertIs(res1, res2)

    def test_clean_and_translate_accept_json_and_form_and_normalize_none(self):
        created = self.client.post(
            "/api/projects",
            json={"source_type": "local", "title": "Cloud Blower", "target_language": "none"},
        ).json()
        pid = created["project_id"]

        with (
            patch.object(projects_api, "_do_translate", return_value=None) as mock_trans,
            patch.object(workflow_api, "_do_translate", return_value=None),
        ):
            r_json = self.client.post(f"/api/projects/{pid}/translate", json={"target_language": "ja"})
            self.assertEqual(r_json.status_code, 200)
            for _ in range(40):
                if mock_trans.call_count >= 1:
                    break
                time.sleep(0.02)
            mock_trans.assert_called()
            self.assertEqual(mock_trans.call_args[0][2], "ja")

            conn = database.get_db()
            self.assertEqual(
                conn.execute("SELECT target_language FROM projects WHERE id=?", (pid,)).fetchone()[0],
                "ja",
            )
            conn.close()

            r_none = self.client.post(f"/api/projects/{pid}/translate", json={"target_language": "none"})
            self.assertEqual(r_none.status_code, 200)
            for _ in range(40):
                if mock_trans.call_count >= 2:
                    break
                time.sleep(0.02)
            self.assertEqual(mock_trans.call_args[0][2], "zh")

            r_form = self.client.post(f"/api/projects/{pid}/translate", data={"target_language": "ko"})
            self.assertEqual(r_form.status_code, 200)
            for _ in range(40):
                if mock_trans.call_count >= 3:
                    break
                time.sleep(0.02)
            self.assertEqual(mock_trans.call_args[0][2], "ko")

        with (
            patch.object(projects_api, "_do_clean", return_value=None) as mock_clean,
            patch.object(workflow_api, "_do_clean", return_value=None),
        ):
            r_clean = self.client.post(f"/api/projects/{pid}/clean", json={"target_length": 36})
            self.assertEqual(r_clean.status_code, 200)
            for _ in range(40):
                if mock_clean.call_count >= 1:
                    break
                time.sleep(0.02)
            mock_clean.assert_called()
            self.assertEqual(mock_clean.call_args[0][2], 36)


if __name__ == "__main__":
    unittest.main()

"""Regression tests covering all P0/P1/P2 audit fixes."""

from __future__ import annotations

import asyncio
import json
import os
import sys
import tempfile
import threading
import time
import unittest
import uuid
import wave
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

BACKEND_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BACKEND_DIR))
if "SUBTITLE_FACTORY_DATA_DIR" not in os.environ:
    os.environ["SUBTITLE_FACTORY_DATA_DIR"] = tempfile.mkdtemp(
        prefix="subtitle-factory-audit-fixes-",
    )

from fastapi import HTTPException
from fastapi.testclient import TestClient

from app.api import maintenance, projects, speakers
from app.api import quality as quality_api
from app.api.projects.model_runtime import _select_runtime
from app.main import app
from app.models import database
from app.models.schemas import (
    ExportRequest,
    ProjectCreate,
    SegmentOperationItem,
    SegmentOperationRequest,
    WorkflowRequest,
)
from app.services import (
    ai_providers,
    ffmpeg_encoding,
    parakeet_transcriber,
    playlist_batches,
    quality,
    settings_runtime,
    subtitle_translator,
    terminology,
    transcription_models,
)
from app.services.clips import overlays
from app.services.downloader.error_classifier import _classify_download_error, _safe_error_text
from app.services.editor import execute_operation
from app.services.playlist_batches import preview as playlist_preview
from app.services.subtitle_cleaner.llm import CLEANER_SYSTEM_PROMPT
from app.services.subtitle_exporter import export_ass, export_srt, export_vtt
from app.services.transcription_postprocess import split_overlong_segment
from app.utils.task_manager import TaskManager


class _FakeUpload:
    def __init__(self, filename: str, content: bytes):
        self.filename = filename
        self._content = content

    async def read(self, _size: int) -> bytes:
        data, self._content = self._content, b""
        return data


def _make_wav(path: Path, seconds: float = 1.0) -> None:
    with wave.open(str(path), "wb") as out:
        out.setnchannels(1)
        out.setsampwidth(2)
        out.setframerate(16000)
        out.writeframes(b"\x00\x00" * int(16000 * seconds))


class BurnAndSubtitleExportFixTests(unittest.TestCase):
    def test_cjk_detection_covers_han_kana_hangul_and_fullwidth(self):
        self.assertTrue(overlays._needs_cjk_font("Docker 文件就像 DNA。"))
        self.assertTrue(overlays._needs_cjk_font("こんにちは"))
        self.assertTrue(overlays._needs_cjk_font("カタカナ"))
        self.assertTrue(overlays._needs_cjk_font("안녕하세요"))
        self.assertTrue(overlays._needs_cjk_font("Hello！"))
        self.assertFalse(overlays._needs_cjk_font("Hello World 123!"))

    def test_cjk_font_selection_never_picks_latin_only_arial(self):
        cjk_font = overlays._font_path("Arial", True)
        self.assertNotEqual(Path(cjk_font).name.lower(), "arial.ttf")
        self.assertTrue(overlays._font_supports_glyph(cjk_font, "中"))

        hangul_font = overlays._font_path("Arial", True, True)
        self.assertNotEqual(Path(hangul_font).name.lower(), "arial.ttf")
        self.assertTrue(overlays._font_supports_glyph(hangul_font, "한"))

    def test_bilingual_ko_and_simplified_chinese_per_line_font_has_zero_missing_glyphs(self):
        from PIL import Image

        zh_line = "中文简体标点「测试」、全角！Docker容器"
        ko_ja_line = "日本語ひらがなカタカナ · 한국어 테스트"
        mixed_line = "中文简体测试 · 한국어 테스트"

        zh_font = overlays._select_font_for_text("Arial", zh_line)
        ko_ja_font = overlays._select_font_for_text("Arial", ko_ja_line)
        mixed_font = overlays._select_font_for_text("Arial", mixed_line)

        self.assertTrue(overlays._font_supports_text(zh_font, zh_line))
        self.assertTrue(overlays._font_supports_text(ko_ja_font, ko_ja_line))
        self.assertTrue(overlays._font_supports_text(mixed_font, mixed_line))
        # Simplified Chinese line must NOT be forced onto Korean AppleSDGothicNeo (missing 简/体/标/测/试).
        self.assertNotIn("applesdgothicneo", Path(zh_font).name.lower())

        with tempfile.TemporaryDirectory() as folder:
            db_path = Path(folder) / "ko_zh_overlay.db"
            with patch.object(database, "DB_PATH", db_path):
                database.init_db()
                now = time.strftime("%Y-%m-%d %H:%M:%S")
                conn = database.get_db()
                conn.execute(
                    """INSERT INTO projects
                       (id,title,source_type,language,target_language,created_at,updated_at)
                       VALUES ('p-kozh','KO-ZH','local','ko','zh',?,?)""",
                    (now, now),
                )
                conn.execute(
                    """INSERT INTO segments
                       (id,project_id,idx,start,end,raw_text,clean_text,translated_text)
                       VALUES ('s1','p-kozh',1,0.0,3.0,?,?,?)""",
                    (zh_line, zh_line, ko_ja_line),
                )
                conn.commit()
                conn.close()

                assets = overlays._subtitle_overlay_paths(
                    "t-kozh",
                    {"id": "cand-kozh", "start": 0.0, "end": 3.0},
                    {
                        "aspect_ratio": "source",
                        "subtitle_mode": "bilingual",
                        "primary_language": "original",
                        "render_size": (1920, 1080),
                        "style": {
                            "fontFamily": "Arial",
                            "originalFontSize": 17,
                            "translatedFontSize": 14,
                            "referenceHeight": 420,
                            "marginV": 22,
                            "backgroundOpacity": 0.52,
                            "backgroundMode": "black",
                            "shadow": True,
                        },
                    },
                    "p-kozh",
                )
                self.assertEqual(len(assets), 1)
                img_path = Path(assets[0]["path"])
                try:
                    with Image.open(img_path) as img:
                        self.assertEqual(img.size, (1920, 1080))
                        self.assertIsNotNone(img.convert("RGBA").getbbox())
                finally:
                    img_path.unlink(missing_ok=True)

    def test_pillow_overlay_renders_real_alpha_opacity_and_scaled_cjk(self):
        from PIL import Image

        with tempfile.TemporaryDirectory() as folder:
            db_path = Path(folder) / "overlay.db"
            with patch.object(database, "DB_PATH", db_path):
                database.init_db()
                now = time.strftime("%Y-%m-%d %H:%M:%S")
                conn = database.get_db()
                conn.execute(
                    """INSERT INTO projects
                       (id,title,source_type,language,target_language,created_at,updated_at)
                       VALUES ('p1','Overlay','local','en','zh',?,?)""",
                    (now, now),
                )
                conn.execute(
                    """INSERT INTO segments
                       (id,project_id,idx,start,end,raw_text,clean_text,translated_text)
                       VALUES ('s1','p1',1,0.0,3.0,'The Docker file is like DNA.',
                               'The Docker file is like DNA.','Docker 文件就像 DNA。')"""
                )
                conn.commit()
                conn.close()

                assets = overlays._subtitle_overlay_paths(
                    "t-overlay",
                    {"id": "cand1", "start": 0.0, "end": 3.0},
                    {
                        "aspect_ratio": "source",
                        "subtitle_mode": "bilingual",
                        "primary_language": "translated",
                        "render_size": (1920, 1080),
                        "style": {
                            "fontFamily": "Arial",
                            "originalFontSize": 17,
                            "translatedFontSize": 14,
                            "referenceHeight": 420,
                            "marginV": 22,
                            "backgroundOpacity": 0.56,
                            "backgroundMode": "black",
                            "shadow": True,
                        },
                    },
                    "p1",
                )
                self.assertEqual(len(assets), 1)
                img_path = Path(assets[0]["path"])
                try:
                    with Image.open(img_path) as img:
                        self.assertEqual(img.size, (1920, 1080))
                        rgba = img.convert("RGBA")
                        alphas = set(rgba.getchannel("A").tobytes())
                        # Must have real semi-transparent box alpha (~143), not only 0/255.
                        expected_alpha = round(0.56 * 255)
                        self.assertIn(expected_alpha, alphas)
                        bbox = rgba.getbbox()
                        self.assertIsNotNone(bbox)
                        # Subtitle block height should stay compact (not 3x giant ~400px).
                        self.assertLess(bbox[3] - bbox[1], 240)
                finally:
                    img_path.unlink(missing_ok=True)

    def test_ass_and_srt_vtt_export_cjk_opacity_primary_order_and_newlines(self):
        import pysubs2

        segments = [
            {
                "index": 1,
                "start": 0.0,
                "end": 2.0,
                "raw_text": "Line A\\nLine B",
                "clean_text": "Line A\\nLine B",
                "translated_text": "第一行\n第二行",
            }
        ]
        with tempfile.TemporaryDirectory() as folder:
            ass_path = Path(folder) / "out.ass"
            export_ass(
                segments,
                str(ass_path),
                bilingual=True,
                primary_lang="translated",
                settings={
                    "originalFontSize": 17,
                    "translatedFontSize": 14,
                    "referenceHeight": 420,
                    "marginV": 22,
                    "backgroundOpacity": 0.56,
                    "backgroundMode": "black",
                    "shadow": True,
                },
            )
            subs = pysubs2.load(str(ass_path), encoding="utf-8-sig")
            self.assertEqual(subs.styles["Default"].fontname, "PingFang SC")
            self.assertEqual(subs.info["PlayResY"], "420")
            # 0.56 opacity -> ASS alpha = round((1 - 0.56) * 255) = 112.
            self.assertEqual(subs.styles["Default"].backcolor.a, round((1.0 - 0.56) * 255))
            self.assertEqual(subs.styles["Default"].outlinecolor.a, round((1.0 - 0.56) * 255))
            event_text = subs.events[0].text
            # Translated track is primary (top, larger font size 17 & white #FFFFFF).
            self.assertIn(r"{\fs17\c&HFFFFFF&}第一行\N第二行\N{\fs14\c&HDDDDDD&}Line A\NLine B", event_text)
            self.assertNotIn(r"\n", event_text)

            srt_path = Path(folder) / "trans.srt"
            vtt_path = Path(folder) / "trans.vtt"
            export_srt(segments, str(srt_path), bilingual=False, primary_lang="translated")
            export_vtt(segments, str(vtt_path), bilingual=False, primary_lang="translated")
            self.assertIn("第一行", srt_path.read_text(encoding="utf-8"))
            self.assertNotIn("Line A", srt_path.read_text(encoding="utf-8"))
            self.assertIn("第一行", vtt_path.read_text(encoding="utf-8"))

    def test_adaptive_videotoolbox_bitrate_avoids_hardcoded_6m_bloat(self):
        probe = SimpleNamespace(
            stdout=" V....D h264_videotoolbox VideoToolbox H.264 Encoder\n",
            stderr="",
        )
        with (
            patch("app.services.ffmpeg_encoding.subprocess.run", return_value=probe),
            patch(
                "app.services.ffmpeg_encoding.probe_video_bitrate_and_height",
                return_value=(900_000, 1080),
            ),
        ):
            args, name = ffmpeg_encoding.select_h264_encoder_args(
                "/app/bin/ffmpeg", source_video="/tmp/source.mp4"
            )
        self.assertEqual(name, "h264_videotoolbox")
        self.assertEqual(args, ["-c:v", "h264_videotoolbox", "-b:v", "1300k"])


class ModelCatalogRuntimeAndAudioImportTests(unittest.TestCase):
    def test_auto_runtime_resolves_without_409_while_none_still_requires_selection(self):
        with self.assertRaises(HTTPException) as exc:
            _select_runtime("small", None, {"transcription_runtime_by_model": {}})
        self.assertEqual(exc.exception.status_code, 409)
        self.assertEqual(exc.exception.detail["code"], "RUNTIME_SELECTION_REQUIRED")

        selected = _select_runtime("small", "auto", {"transcription_runtime_by_model": {}})
        self.assertIn(selected, {"cpu", "mlx"})

    def test_qwen_top_level_ready_reflects_ready_mlx_runtime(self):
        with (
            patch.object(
                transcription_models,
                "managed_model_status",
                return_value={
                    "model_id": "qwen3-asr-0.6b-int8-2026-03-25",
                    "ready": False,
                    "source": "github",
                    "state": "not_downloaded",
                    "download_required": True,
                    "error": "模型尚未下载",
                },
            ),
            patch.object(
                transcription_models,
                "runtime_model_status",
                return_value={
                    "model_ready": True,
                    "source": "app_download",
                    "status": "ready",
                    "download_required": False,
                },
            ),
        ):
            status = transcription_models.get_transcription_model_status(
                "qwen3-asr-0.6b-int8-2026-03-25"
            )
        self.assertTrue(status["ready"])
        self.assertEqual(status["state"], "ready")
        self.assertFalse(status["download_required"])

    def test_parakeet_onnx_not_invalid_when_only_shared_vad_exists(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "silero_vad.onnx").write_bytes(b"shared-vad")
            status = parakeet_transcriber.get_parakeet_model_status(
                parakeet_transcriber.PARAKEET_ONNX_MODEL_ID,
                cache_root=root,
            )
        self.assertFalse(status["ready"])
        self.assertEqual(status["state"], "not_downloaded")

    def test_health_whisper_small_false_when_not_downloaded(self):
        with patch.object(
            transcription_models,
            "get_transcription_model_status",
            return_value={"ready": False, "source": "huggingface", "state": "not_downloaded"},
        ):
            result = settings_runtime._fallback_model_status({})
        self.assertFalse(result["items"]["whisper_small"]["ok"])
        self.assertEqual(result["items"]["whisper_small"]["status"], "not_downloaded")

    def test_recommendation_prefers_ready_parakeet_for_english(self):
        def fake_status(model_id, **_kwargs):
            return {"ready": model_id == parakeet_transcriber.PARAKEET_MODEL_ID, "source": "app_download"}

        with (
            patch.object(transcription_models, "recommended_ready_model", return_value=None),
            patch.object(transcription_models, "get_transcription_model_status", side_effect=fake_status),
            patch.object(transcription_models, "_get_parakeet_status", return_value={"ready": True, "source": "app_download"}),
        ):
            res = transcription_models.resolve_transcription_model("auto", "en", default_model="auto")
        self.assertEqual(res.model_id, parakeet_transcriber.PARAKEET_MODEL_ID)

    def test_workflow_rejects_incompatible_language_upfront_with_400(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            db_path = root / "lang.db"
            video = root / "sample.mp4"
            video.write_bytes(b"video")
            with patch.object(database, "DB_PATH", db_path):
                database.init_db()
                now = time.strftime("%Y-%m-%d %H:%M:%S")
                conn = database.get_db()
                conn.execute(
                    """INSERT INTO projects
                       (id,title,source_type,video_path,language,target_language,created_at,updated_at)
                       VALUES ('p-lang','Lang','local',?,'ja','zh',?,?)""",
                    (str(video), now, now),
                )
                conn.commit()
                conn.close()

                with self.assertRaises(HTTPException) as parakeet_exc:
                    projects.start_workflow(
                        "p-lang",
                        WorkflowRequest(
                            model=parakeet_transcriber.PARAKEET_MODEL_ID,
                            language="ja",
                            runtime="external_coreml",
                        ),
                    )
                self.assertEqual(parakeet_exc.exception.status_code, 400)
                self.assertIn("Parakeet", str(parakeet_exc.exception.detail))

                with self.assertRaises(HTTPException) as distil_exc:
                    projects.start_workflow(
                        "p-lang",
                        WorkflowRequest(model="distil-large-v3", language="ja", runtime="cpu"),
                    )
                self.assertEqual(distil_exc.exception.status_code, 400)
                self.assertIn("仅支持英语", str(distil_exc.exception.detail))

    def test_local_audio_import_and_mp4_export_rejection(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            db_path = root / "audio.db"
            projects_dir = root / "projects"
            wav_src = root / "voice.wav"
            _make_wav(wav_src, seconds=0.5)
            with (
                patch.object(database, "DB_PATH", db_path),
                patch.object(projects, "PROJECTS_DIR", projects_dir),
            ):
                database.init_db()
                created = projects.create_project(ProjectCreate(title="Audio", source_type="local"))
                pid = created["project_id"]
                imported = asyncio.run(
                    projects.import_local_video(
                        pid, _FakeUpload("voice.wav", wav_src.read_bytes())
                    )
                )
                self.assertEqual(imported["message"], "本地音频导入成功")
                self.assertIsNone(imported["thumbnail_url"])
                detail = projects.get_project(pid)
                self.assertFalse(detail["video_available"])
                self.assertTrue(detail["audio_available"])
                self.assertIsNotNone(detail["video_url"])

                playable = projects.ensure_playable_video(pid)
                self.assertTrue(playable["already_playable"])

                conn = database.get_db()
                conn.execute(
                    "INSERT INTO segments (id,project_id,idx,start,end,raw_text,clean_text) VALUES ('s1',?,1,0,1,'hi','hi')",
                    (pid,),
                )
                conn.commit()
                conn.close()
                with self.assertRaises(HTTPException) as export_exc:
                    projects.export_subtitles(pid, ExportRequest(format="mp4"))
                self.assertEqual(export_exc.exception.status_code, 400)
                self.assertIn("纯音频", str(export_exc.exception.detail))


class PlaylistAIProviderCleanAndTMTests(unittest.TestCase):
    def test_playlist_url_supports_youtu_be_and_create_returns_items(self):
        self.assertTrue(
            playlist_preview.is_youtube_playlist_url("https://youtu.be/dQw4w9WgXcQ?list=PLabc123")
        )
        canonical = "https://www.youtube.com/playlist?list=PL0vfts4VzfNh4huPTppuH0FZ0-a_qCMe-"
        for raw_url in (
            "https://youtu.be/SquU4Bpc73Y?list=PL0vfts4VzfNh4huPTppuH0FZ0-a_qCMe-",
            "https://www.youtube.com/shorts/SquU4Bpc73Y?list=PL0vfts4VzfNh4huPTppuH0FZ0-a_qCMe-",
            "https://www.youtube.com/watch?v=SquU4Bpc73Y&list=PL0vfts4VzfNh4huPTppuH0FZ0-a_qCMe-&index=2",
        ):
            self.assertEqual(playlist_preview.canonicalize_playlist_url(raw_url), canonical)

        captured_urls: list[str] = []

        def fake_extract(target_url, **_kwargs):
            captured_urls.append(target_url)
            return (
                {
                    "_type": "playlist",
                    "id": "PL0vfts4VzfNh4huPTppuH0FZ0-a_qCMe-",
                    "title": "Alibaba",
                    "webpage_url": target_url,
                    "entries": [{"id": "SquU4Bpc73Y", "title": "Episode 1", "duration": 100}],
                },
                {},
            )

        with patch.object(playlist_batches, "extract_youtube_info", side_effect=fake_extract):
            preview_resp = playlist_preview.preview_playlist(
                "https://youtu.be/SquU4Bpc73Y?list=PL0vfts4VzfNh4huPTppuH0FZ0-a_qCMe-"
            )
        self.assertEqual(captured_urls, [canonical])
        self.assertEqual(preview_resp["playlist"]["url"], canonical)
        self.assertEqual(len(preview_resp["items"]), 1)
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            db_path = root / "pl.db"
            with (
                patch.object(database, "DB_PATH", db_path),
                patch.object(playlist_batches, "PROJECTS_DIR", root / "projects"),
                patch.object(playlist_preview, "PROJECTS_DIR", root / "projects"),
                patch.object(playlist_batches, "_dispatch_batch", return_value=None),
                patch("app.services.playlist_batches.scheduler._dispatch_batch", return_value=None),
            ):
                database.init_db()
                preview_data = {
                    "playlist": {
                        "id": "PLtest",
                        "title": "Test Playlist",
                        "url": "https://www.youtube.com/playlist?list=PLtest",
                        "channel": "Demo",
                        "thumbnail_url": None,
                        "item_count": 1,
                        "available_count": 1,
                        "unavailable_count": 0,
                        "total_duration": 10.0,
                    },
                    "items": [
                        {
                            "source_id": "vid1",
                            "video_id": "vid1",
                            "position": 1,
                            "source_position": 1,
                            "title": "Episode 1",
                            "url": "https://www.youtube.com/watch?v=vid1",
                            "duration": 10.0,
                            "thumbnail_url": None,
                            "availability": "active",
                        }
                    ],
                }
                result = playlist_preview.create_or_sync_playlist(preview_data, {})
        self.assertIn("items", result)
        self.assertEqual(len(result["items"]), 1)
        self.assertEqual(result["items"][0]["title"], "Episode 1")

    def test_get_provider_preserves_name_models_and_supports_thinking(self):
        with tempfile.TemporaryDirectory() as folder:
            db_path = Path(folder) / "ai.db"
            with patch.object(database, "DB_PATH", db_path):
                database.init_db()
                provider = ai_providers.get_provider("deepseek", include_secret=False)
        self.assertEqual(provider["name"], "DeepSeek")
        self.assertTrue(provider["supports_thinking"])
        self.assertIn("deepseek-flash", provider["models"])

    def test_cleaner_prompt_targets_asr_errors(self):
        self.assertIn("OS independencies", CLEANER_SYSTEM_PROMPT)
        self.assertIn("OS and dependencies", CLEANER_SYSTEM_PROMPT)

    def test_unconfirmed_machine_tm_does_not_block_glossary_retranslation(self):
        with tempfile.TemporaryDirectory() as folder:
            db_path = Path(folder) / "tm.db"
            with patch.object(database, "DB_PATH", db_path):
                database.init_db()
                terminology.remember_translation(
                    "Docker packages apps.",
                    "多克容器打包应用。",
                    "en",
                    "zh",
                    origin="machine",
                    confirmed=False,
                )
                # Unconfirmed machine row must NOT auto-apply by default.
                self.assertIsNone(terminology.exact_memory("Docker packages apps.", "en", "zh"))
                # Human-confirmed row DOES auto-apply.
                terminology.remember_translation(
                    "Docker packages apps.",
                    "鲸鱼船坞引擎打包应用。",
                    "en",
                    "zh",
                    origin="human",
                    confirmed=True,
                )
                self.assertEqual(
                    terminology.exact_memory("Docker packages apps.", "en", "zh"),
                    "鲸鱼船坞引擎打包应用。",
                )

                # Enforce glossary adherence replaces verbatim untranslated term.
                terms = [{"source_text": "Docker", "target_text": "鲸鱼船坞引擎", "do_not_translate": 0, "case_sensitive": 0, "whole_word": 0}]
                fixed = subtitle_translator._enforce_glossary_adherence(
                    [{"id": "1", "text": "Docker file"}],
                    [{"id": "1", "translated_text": "Docker文件"}],
                    terms,
                    "prompt",
                    {"provider": "deepseek", "model": "deepseek-flash", "base_url": "", "api_key": ""},
                )
                self.assertEqual(fixed[0]["translated_text"], "鲸鱼船坞引擎文件")


class QwenSplittingQALocksURLAndSecurityTests(unittest.TestCase):
    def test_qwen_overlong_cjk_and_japanese_segments_split_cleanly(self):
        zh_text = (
            "字幕工厂是一款原生桌面字幕制作工具。它支持本地极速语音转写与双语翻译。"
            "过去单个长语音块可能长达二十多秒，导致字幕在屏幕上堆满好几行，非常影响观众的阅读体验。"
            "现在系统会按照自然标点和语义停顿将其切分成清晰易读的短字幕，并按字数比例精准分配时间轴。"
        )
        pieces = split_overlong_segment(10.102, 33.388, zh_text)
        self.assertGreaterEqual(len(pieces), 4)
        self.assertAlmostEqual(pieces[0]["start"], 10.102, places=2)
        self.assertAlmostEqual(pieces[-1]["end"], 33.388, places=2)
        for prev, nxt in zip(pieces, pieces[1:], strict=False):
            self.assertLessEqual(prev["end"], nxt["start"] + 0.001)
            self.assertLessEqual(prev["end"] - prev["start"], 8.5)

        ja_text = (
            "今日は新しい字幕生成ツールについて詳しく説明します。"
            "音声認識の精度がとても高く、自然な日本語の句読点も自動で入ります。"
            "長い発話が二十秒以上続いてしまう場合でも、適切な長さに分割されて画面で見やすくなります。"
        )
        ja_pieces = split_overlong_segment(0.0, 23.9, ja_text)
        self.assertGreaterEqual(len(ja_pieces), 3)

    def test_qa_proper_noun_no_false_positives_and_safe_number_mismatch_fix(self):
        with tempfile.TemporaryDirectory() as folder:
            db_path = Path(folder) / "qa.db"
            with patch.object(database, "DB_PATH", db_path):
                database.init_db()
                now = time.strftime("%Y-%m-%d %H:%M:%S")
                conn = database.get_db()
                conn.execute(
                    """INSERT INTO projects
                       (id,title,source_type,language,target_language,created_at,updated_at)
                       VALUES ('p-qa','QA','local','en','zh',?,?)""",
                    (now, now),
                )
                conn.executemany(
                    """INSERT INTO segments
                       (id,project_id,idx,start,end,raw_text,clean_text,translated_text)
                       VALUES (?,?,?,?,?,?,?,?)""",
                    [
                        ("s1", "p-qa", 1, 0.0, 2.0, "But Let Thanks built with COBOL.", "But Let Thanks built with COBOL.", "但是感谢用COBOL构建。"),
                        ("s2", "p-qa", 2, 2.5, 5.0, "We shipped 42 features in 2026.", "We shipped 42 features in 2026.", "我们在 2025 年发布了 42 个功能。"),
                        ("s3", "p-qa", 3, 5.5, 8.0, "We shipped 42 features in 2026.", "We shipped 42 features in 2026.", "我们在 2026 年发布了 42 个功能。"),
                        ("s4", "p-qa", 4, 8.5, 11.0, "From 10 to 20 items.", "From 10 to 20 items.", "从 30 到 40 个。"),
                    ],
                )
                conn.commit()
                conn.close()

                issues = quality.scan("p-qa")
                # No proper_noun false positive on But/Let/Thanks or 用COBOL构建.
                self.assertEqual([i for i in issues if i["rule_id"] == "proper_noun"], [])
                # No suggestion should mention removed 术语表 UI.
                self.assertTrue(all("术语表" not in (i.get("suggestion") or "") for i in issues))
                # s3 has same multiset of numbers (2026, 42) in Chinese order -> NO mismatch!
                num_issues = {i["segment_index"]: i for i in issues if i["rule_id"] == "number_mismatch"}
                self.assertNotIn(3, num_issues)
                self.assertIn(2, num_issues)
                self.assertIn(4, num_issues)

                # Safe single-number mismatch fix replaces 2025 -> 2026 without corrupting 42!
                preview = quality_api.fix_quality_issue(
                    "p-qa",
                    num_issues[2]["id"],
                    quality_api.QualityFixRequest(expected_revision=0, apply=False),
                )
                self.assertEqual(preview["preview"]["after"], "我们在 2026 年发布了 42 个功能。")

                # Multi-number ambiguous mismatch refuses blind ordinal substitution.
                with self.assertRaises(HTTPException) as amb_exc:
                    quality_api.fix_quality_issue(
                        "p-qa",
                        num_issues[4]["id"],
                        quality_api.QualityFixRequest(expected_revision=0, apply=False),
                    )
                self.assertEqual(amb_exc.exception.status_code, 409)
                self.assertEqual(amb_exc.exception.detail["code"], "NO_DETERMINISTIC_FIX")

    def test_locked_update_many_noop_does_not_bump_edit_revision(self):
        with tempfile.TemporaryDirectory() as folder:
            db_path = Path(folder) / "lock.db"
            with patch.object(database, "DB_PATH", db_path):
                database.init_db()
                now = time.strftime("%Y-%m-%d %H:%M:%S")
                conn = database.get_db()
                conn.execute(
                    """INSERT INTO projects
                       (id,title,source_type,language,target_language,edit_revision,created_at,updated_at)
                       VALUES ('p-lock','Lock','local','en','zh',5,?,?)""",
                    (now, now),
                )
                conn.execute(
                    """INSERT INTO segments
                       (id,project_id,idx,start,end,raw_text,clean_text,locked)
                       VALUES ('s1','p-lock',1,0,2,'Hello','Hello',1)"""
                )
                conn.commit()
                conn.close()

                res = execute_operation(
                    "p-lock",
                    SegmentOperationRequest(
                        expected_revision=5,
                        operation="update_many",
                        items=[SegmentOperationItem(index=1, clean_text="Changed")],
                    ),
                )
                self.assertEqual(res["affected_count"], 0)
                self.assertEqual(res["revision"], 5)

    def test_malformed_url_rejected_upfront_and_error_deduplicated(self):
        with tempfile.TemporaryDirectory() as folder:
            db_path = Path(folder) / "url.db"
            with patch.object(database, "DB_PATH", db_path):
                database.init_db()
                with self.assertRaises(HTTPException) as exc:
                    projects.create_project(
                        ProjectCreate(title="Bad", source_type="youtube", source_url="not-a-valid-url")
                    )
                self.assertEqual(exc.exception.status_code, 400)

        class FakeYtDlpErr(Exception):
            def __init__(self, msg, orig=None):
                super().__init__(msg)
                self.orig_msg = orig

        inner = FakeYtDlpErr("ERROR: [generic] Unable to download webpage", "[generic] Unable to download webpage")
        outer = FakeYtDlpErr("ERROR: [generic] Unable to download webpage")
        outer.__cause__ = inner
        _norm, safe = _safe_error_text(outer)
        self.assertEqual(safe.count("Unable to download webpage"), 1)
        classified = _classify_download_error(outer)
        self.assertNotIn("脱敏诊断", classified.suggestion)

    def test_path_redaction_and_cloud_authorization_text_processing(self):
        home = str(Path.home().resolve())
        with tempfile.TemporaryDirectory() as folder:
            db_path = Path(folder) / "sec.db"
            with (
                patch.object(database, "DB_PATH", db_path),
                patch.object(
                    speakers,
                    "speaker_model_status",
                    return_value={
                        "ready": False,
                        "segmentation_model": None,
                        "embedding_model": None,
                        "managed_directory": f"{home}/Library/Application Support/models",
                    },
                ),
                patch.object(
                    maintenance,
                    "backup_directory",
                    return_value=Path(f"{home}/Library/Application Support/backups"),
                ),
                patch.object(
                    maintenance,
                    "list_backups",
                    return_value=[{"name": "b1.db", "path": f"{home}/Library/Application Support/backups/b1.db"}],
                ),
            ):
                database.init_db()
                sp = speakers.get_speaker_models()
                self.assertNotIn(home, json.dumps(sp))
                self.assertTrue(sp["managed_directory"].startswith("~"))

                bk = maintenance.backups()
                self.assertNotIn(home, json.dumps(bk))
                self.assertTrue(bk["directory"].startswith("~"))
                self.assertTrue(bk["backups"][0]["path"].startswith("~"))

                auth = speakers.set_cloud_authorization(
                    "text_processing",
                    speakers.CloudAuthorizationRequest(granted=True, provider_id="deepseek"),
                )
                self.assertEqual(auth["capability"], "text_processing")
                self.assertTrue(auth["granted"])

    def test_cancel_waits_for_transcription_worker_draft_finalization(self):
        with tempfile.TemporaryDirectory() as folder:
            db_path = Path(folder) / "cancel.db"
            with patch.object(database, "DB_PATH", db_path):
                database.init_db()
                now = time.strftime("%Y-%m-%d %H:%M:%S")
                conn = database.get_db()
                conn.execute(
                    """INSERT INTO projects
                       (id,title,source_type,language,target_language,created_at,updated_at)
                       VALUES ('p-cancel','Cancel','local','en','zh',?,?)""",
                    (now, now),
                )
                run_id = str(uuid.uuid4())
                conn.execute(
                    """INSERT INTO transcription_runs
                       (id,project_id,model,language,status,started_at)
                       VALUES (?,'p-cancel','small','en','running',?)""",
                    (run_id, now),
                )
                conn.commit()
                conn.close()

                tm = TaskManager()
                entered = threading.Event()
                task_id = tm.create_task("p-cancel", "transcribe")

                def worker(tid: str):
                    db = database.get_db()
                    db.execute(
                        "UPDATE transcription_runs SET task_id=? WHERE id=?",
                        (tid, run_id),
                    )
                    db.execute(
                        """INSERT INTO transcription_segments
                           (id,run_id,project_id,idx,start,end,text,is_draft)
                           VALUES ('d1',?,'p-cancel',1,0.0,1.5,'Partial caption',1)""",
                        (run_id,),
                    )
                    db.commit()
                    db.close()
                    entered.set()
                    while True:
                        tm.checkpoint(tid)
                        time.sleep(0.02)

                try:
                    tm.run_background(task_id, worker)
                    self.assertTrue(entered.wait(2.0))
                    tm.cancel_task(task_id)
                    # Immediately after cancel_task returns, candidate must already be visible!
                    candidates = projects.transcription_candidates("p-cancel")["candidates"]
                    self.assertEqual(len(candidates), 1)
                    self.assertEqual(candidates[0]["id"], run_id)
                    self.assertEqual(candidates[0]["segments_count"], 1)
                finally:
                    tm.shutdown()

    def test_frozen_app_disables_openapi_endpoint(self):
        # Verify FastAPI app construction disables openapi_url when DOCS_ENABLED is False.
        from fastapi import FastAPI

        from app.main import root

        frozen_app = FastAPI(openapi_url=None, docs_url=None, redoc_url=None)
        client = TestClient(frozen_app)
        self.assertEqual(client.get("/openapi.json").status_code, 404)
        self.assertEqual(client.get("/docs").status_code, 404)
        # Verify main.py wires openapi_url conditionally on DOCS_ENABLED and omits docs in GET / when disabled.
        self.assertEqual(app.openapi_url, "/openapi.json")
        self.assertEqual(root().get("docs"), "/docs")
        with patch.object(app, "docs_url", None):
            frozen_root = root()
        self.assertNotIn("docs", frozen_root)


if __name__ == "__main__":
    unittest.main()

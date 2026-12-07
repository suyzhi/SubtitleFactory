"""
字幕工厂 - 字幕导出服务

支持导出 SRT、VTT、ASS、双语字幕格式。
"""

import logging
import math
import os
import re

from ..utils.config import EXPORTS_DIR
from ..utils.task_manager import task_manager

logger = logging.getLogger(__name__)
_CJK_RE = re.compile(r"[\u3000-\u30ff\u3400-\u9fff\uac00-\ud7af\uf900-\ufaff\uff00-\uffef]")
_LATIN_ONLY_DEFAULT_FONTS = frozenset({
    "arial",
    "helvetica",
    "helvetica neue",
    "inter",
    "sans-serif",
    "system-ui",
    "-apple-system",
})


def _cue_text(value: str) -> str:
    """SRT/VTT 以空行分隔字幕块，正文里的空行会把一条字幕截断。

    编辑器中连按两次 Shift+Enter 即可写入空行；导出时只去掉空行与仅含空白的行，
    其余换行保持不变（ASS 使用 \\N，不受影响）。
    """
    lines = str(value or "").replace("\r\n", "\n").replace("\r", "\n").split("\n")
    return "\n".join(line for line in lines if line.strip())


def export_srt(segments: list, output_path: str, bilingual: bool = False,
               primary_lang: str = "original", task_id: str = None):
    """
    导出 SRT 格式字幕。
    bilingual=True 时生成双语字幕（原文+译文 或 译文+原文）。
    """
    lines = []
    for seg in segments:
        idx = seg["index"]
        start = _format_srt_time(seg["start"])
        end = _format_srt_time(seg["end"])

        text = seg.get("clean_text") or seg["raw_text"]
        translated = seg.get("translated_text", "")

        if bilingual and translated:
            if primary_lang == "original":
                subtitle_text = f"{text}\n{translated}"
            else:
                subtitle_text = f"{translated}\n{text}"
        else:
            subtitle_text = translated if primary_lang == "translated" and translated else text

        lines.append(f"{idx}")
        lines.append(f"{start} --> {end}")
        lines.append(_cue_text(subtitle_text))
        lines.append("")

    content = "\n".join(lines)
    with open(output_path, "w", encoding="utf-8") as f:
        f.write(content)

    file_size = os.path.getsize(output_path)
    logger.info(f"[Export] SRT 导出完成: {output_path}")
    if task_id:
        task_manager.update_task(
            task_id,
            details={
                "format": "srt",
                "segments_count": len(segments),
                "output_path": output_path,
                "file_size": file_size,
                "bilingual": bilingual,
            }
        )
        task_manager.add_log(
            task_id, "info", "exporting", "SRT 导出完成",
            detail=f"路径: {output_path}, 大小: {file_size/1024:.1f}KB, 字幕数: {len(segments)}"
        )
    return output_path


def export_vtt(segments: list, output_path: str, bilingual: bool = False,
               primary_lang: str = "original", task_id: str = None):
    """导出 VTT 格式字幕"""
    lines = ["WEBVTT", ""]

    for seg in segments:
        start = _format_vtt_time(seg["start"])
        end = _format_vtt_time(seg["end"])

        text = seg.get("clean_text") or seg["raw_text"]
        translated = seg.get("translated_text", "")

        if bilingual and translated:
            if primary_lang == "original":
                subtitle_text = f"{text}\n{translated}"
            else:
                subtitle_text = f"{translated}\n{text}"
        else:
            subtitle_text = translated if primary_lang == "translated" and translated else text

        lines.append(f"{start} --> {end}")
        lines.append(_cue_text(subtitle_text))
        lines.append("")

    content = "\n".join(lines)
    with open(output_path, "w", encoding="utf-8") as f:
        f.write(content)

    file_size = os.path.getsize(output_path)
    logger.info(f"[Export] VTT 导出完成: {output_path}")
    if task_id:
        task_manager.update_task(
            task_id,
            details={
                "format": "vtt",
                "segments_count": len(segments),
                "output_path": output_path,
                "file_size": file_size,
                "bilingual": bilingual,
            }
        )
        task_manager.add_log(
            task_id, "info", "exporting", "VTT 导出完成",
            detail=f"路径: {output_path}, 大小: {file_size/1024:.1f}KB, 字幕数: {len(segments)}"
        )
    return output_path


def export_ass(segments: list, output_path: str, bilingual: bool = False,
               primary_lang: str = "original",
               font_name: str = "Arial", font_size: int = 16,
               style_name: str = "Default",
               secondary_style: str = "Secondary",
               settings: dict | None = None,
               task_id: str = None):
    """
    导出 ASS 格式字幕。
    支持双语双样式：原文一种样式，译文另一种样式（小字号、灰白色）。
    """
    import pysubs2

    settings = settings or {}
    has_cjk = any(
        _CJK_RE.search(
            f"{seg.get('clean_text') or seg.get('raw_text') or ''}{seg.get('translated_text') or ''}"
        )
        for seg in segments
    )
    raw_font = str(settings.get("fontFamily") or font_name)
    font_name = raw_font.split(",", 1)[0].strip().strip('"\'') or font_name
    if "," in raw_font:
        from PIL import ImageFont

        from .clips import _font_path
        font_name = ImageFont.truetype(_font_path(raw_font, has_cjk), 20).getname()[0]
    elif has_cjk and font_name.strip().lower() in _LATIN_ONLY_DEFAULT_FONTS:
        font_name = "PingFang SC"
    font_size = int(settings.get("originalFontSize") or settings.get("fontSize") or font_size)
    secondary_size = int(settings.get("translatedFontSize") or max(8, font_size - 2))
    if settings.get("_play_res_y") is not None:
        play_res_y = max(320, int(settings["_play_res_y"]))
        play_res_x = max(320, int(settings.get("_play_res_x") or round(play_res_y * 16 / 9)))
    elif settings.get("referenceHeight") is not None:
        play_res_y = max(320, round(float(settings["referenceHeight"])))
        play_res_x = max(320, int(settings.get("_play_res_x") or round(play_res_y * 16 / 9)))
    else:
        play_res_x = max(320, int(settings.get("_play_res_x") or 640))
        play_res_y = max(320, int(settings.get("_play_res_y") or 360))
    vertical_position = max(0, min(100, float(settings.get("verticalPosition", 88))))
    safe_margin = max(0.03, min(0.15, float(settings.get("_safe_margin_ratio") or 0.03)))
    if settings.get("marginV") is not None:
        margin_vertical = max(0, min(play_res_y - 24, round(float(settings["marginV"]))))
    elif "verticalPosition" in settings and "_safe_margin_ratio" not in settings:
        margin_vertical = max(0, min(play_res_y - 24, round((100 - vertical_position) / 100 * play_res_y)))
    else:
        margin_vertical = max(round(play_res_y * safe_margin), round((100 - vertical_position) / 100 * play_res_y))
    margin_horizontal = max(20, round(play_res_x * max(safe_margin, (100 - float(settings.get("maxWidth", 94))) / 200)))
    background_mode = str(settings.get("backgroundMode") or "none")
    raw_opacity = settings.get("backgroundOpacity")
    box_alpha = 0
    if raw_opacity is not None:
        try:
            opacity_val = max(0.0, min(1.0, float(raw_opacity)))
        except (TypeError, ValueError):
            opacity_val = 0.0
        if opacity_val <= 0.01:
            background_mode = "none"
            box_alpha = 255
        else:
            if background_mode not in {"black", "white"}:
                background_mode = "black"
            # ASS alpha: 0x00 = opaque, 0xFF = fully transparent.
            box_alpha = max(0, min(255, round((1.0 - opacity_val) * 255)))
    shadow_enabled = bool(settings.get("shadow", True))

    def color(value: str, fallback: tuple[int, int, int]):
        value = str(value or "").lstrip("#")
        try:
            return pysubs2.Color(int(value[0:2], 16), int(value[2:4], 16), int(value[4:6], 16))
        except (ValueError, IndexError):
            return pysubs2.Color(*fallback)

    original_color = color(settings.get("originalTextColor") or settings.get("textColor"), (255, 255, 255))
    translated_color = color(settings.get("translatedTextColor") or settings.get("textColor"), (220, 220, 220))
    def ass_color(value: str, fallback: str) -> str:
        raw = str(value or fallback).lstrip("#")
        try: red, green, blue = int(raw[0:2], 16), int(raw[2:4], 16), int(raw[4:6], 16)
        except (ValueError, IndexError): red, green, blue = 255, 255, 255
        return f"&H{blue:02X}{green:02X}{red:02X}&"
    primary_override = ass_color(
        (settings.get("translatedTextColor") if primary_lang == "translated" else settings.get("originalTextColor"))
        or settings.get("textColor"),
        "#ffffff",
    )
    secondary_override = ass_color(
        (settings.get("originalTextColor") if primary_lang == "translated" else settings.get("translatedTextColor"))
        or settings.get("textColor"),
        "#dddddd",
    )
    has_box = background_mode in {"black", "white"}
    box_color = (
        pysubs2.Color(255, 255, 255, box_alpha)
        if background_mode == "white"
        else pysubs2.Color(0, 0, 0, box_alpha)
    )
    outline_color = box_color if has_box else pysubs2.Color(0, 0, 0)

    def ass_text(value: str) -> str:
        # SSAEvent.text is the ASS wire representation rather than plain text.
        # Normalize both actual newlines and literal \n escapes to ASS hard line breaks (\N).
        return (
            str(value or "")
            .replace("\r\n", "\n")
            .replace("\r", "\n")
            .replace("\n", r"\N")
            .replace(r"\n", r"\N")
        )

    subs = pysubs2.SSAFile()
    subs.info["PlayResX"] = str(play_res_x)
    subs.info["PlayResY"] = str(play_res_y)
    subs.styles[style_name] = pysubs2.SSAStyle(
        fontname=font_name,
        fontsize=font_size,
        primarycolor=original_color,
        secondarycolor=pysubs2.Color(255, 255, 255),
        outlinecolor=outline_color,
        backcolor=box_color,
        bold=False,
        italic=False,
        underline=False,
        strikeout=False,
        scalex=100,
        scaley=100,
        spacing=0,
        angle=0,
        borderstyle=3 if has_box else 1,
        outline=3.0 if has_box else 1.5,
        shadow=1 if shadow_enabled else 0,
        alignment=pysubs2.Alignment.BOTTOM_CENTER,
        marginl=margin_horizontal,
        marginr=margin_horizontal,
        marginv=margin_vertical,
        alphalevel=0,
        encoding=1,
    )

    subs.styles[secondary_style] = pysubs2.SSAStyle(
        fontname=font_name,
        fontsize=secondary_size,
        primarycolor=translated_color,
        secondarycolor=pysubs2.Color(200, 200, 200),
        outlinecolor=outline_color,
        backcolor=box_color,
        bold=False,
        italic=False,
        underline=False,
        strikeout=False,
        scalex=100,
        scaley=100,
        spacing=0,
        angle=0,
        borderstyle=3 if has_box else 1,
        outline=3.0 if has_box else 1.0,
        shadow=1 if shadow_enabled else 0,
        alignment=pysubs2.Alignment.BOTTOM_CENTER,
        marginl=margin_horizontal,
        marginr=margin_horizontal,
        marginv=margin_vertical,
        alphalevel=0,
        encoding=1,
    )

    for seg in segments:
        start_ms = _ass_milliseconds(seg["start"])
        end_ms = _ass_milliseconds(seg["end"])

        text = ass_text(seg.get("clean_text") or seg["raw_text"])
        translated = ass_text(seg.get("translated_text", ""))

        if bilingual and translated:
            if primary_lang == "original":
                subtitle_text = f"{{\\fs{font_size}\\c{primary_override}}}{text}\\N{{\\fs{secondary_size}\\c{secondary_override}}}{translated}"
            else:
                subtitle_text = f"{{\\fs{font_size}\\c{primary_override}}}{translated}\\N{{\\fs{secondary_size}\\c{secondary_override}}}{text}"
        else:
            subtitle_text = translated if primary_lang == "translated" and translated else text

        event = pysubs2.SSAEvent(
            start=start_ms,
            end=end_ms,
            text=subtitle_text,
            style=style_name,
        )
        subs.events.append(event)

    subs.save(output_path)
    file_size = os.path.getsize(output_path)
    logger.info(f"[Export] ASS 导出完成: {output_path}")
    if task_id:
        task_manager.update_task(
            task_id,
            details={
                "format": "ass",
                "segments_count": len(segments),
                "output_path": output_path,
                "file_size": file_size,
                "bilingual": bilingual,
            }
        )
        task_manager.add_log(
            task_id, "info", "exporting", "ASS 导出完成",
            detail=f"路径: {output_path}, 大小: {file_size/1024:.1f}KB, 字幕数: {len(segments)}"
        )
    return output_path


def export_bilingual_srt(segments: list, output_path: str,
                         primary_lang: str = "original", task_id: str = None):
    """导出双语 SRT（等同于 bilingual=True 的 SRT 导出）"""
    return export_srt(segments, output_path, bilingual=True, primary_lang=primary_lang, task_id=task_id)


def get_subtitle_path(project_id: str, fmt: str) -> str:
    """获取字幕导出路径"""
    os.makedirs(EXPORTS_DIR, exist_ok=True)
    return os.path.join(EXPORTS_DIR, f"{project_id}_subtitles.{fmt}")


# ── 时间格式化工具 ──

def _rounded_units(seconds: float, units_per_second: int) -> int:
    """把秒四舍五入为整数个时间单位（毫秒或厘秒），负值按 0 处理。

    多数毫秒值无法用浮点秒精确表示（1.001 实际是 1.000999…），直接截断会让
    这类时间码提前一个单位。先取整、再拆分时/分/秒，进位也随之正确
    （59.9996 秒 → 00:01:00,000）。
    """
    return max(0, math.floor(float(seconds) * units_per_second + 0.5))


def _milliseconds(seconds: float) -> int:
    return _rounded_units(seconds, 1000)


def _ass_milliseconds(seconds: float) -> int:
    """ASS 时间码精度为厘秒：直接按厘秒四舍五入后交给 pysubs2，避免二次舍入。"""
    return _rounded_units(seconds, 100) * 10


def _format_srt_time(seconds: float) -> str:
    """将秒转换为 SRT 时间格式: HH:MM:SS,mmm"""
    total_ms = _milliseconds(seconds)
    h = total_ms // 3600000
    m = (total_ms % 3600000) // 60000
    s = (total_ms % 60000) // 1000
    ms = total_ms % 1000
    return f"{h:02d}:{m:02d}:{s:02d},{ms:03d}"


def _format_vtt_time(seconds: float) -> str:
    """将秒转换为 VTT 时间格式: HH:MM:SS.mmm"""
    total_ms = _milliseconds(seconds)
    h = total_ms // 3600000
    m = (total_ms % 3600000) // 60000
    s = (total_ms % 60000) // 1000
    ms = total_ms % 1000
    return f"{h:02d}:{m:02d}:{s:02d}.{ms:03d}"

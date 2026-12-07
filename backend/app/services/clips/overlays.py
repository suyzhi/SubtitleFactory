"""Pillow subtitle overlay rendering and FFmpeg filter graph construction for short clips."""

from __future__ import annotations

import json
import re
import tempfile
from functools import lru_cache
from pathlib import Path
from typing import Any

from ...models.database import get_db
from .common import ASPECT_DIMENSIONS, ClipError

_CJK_RE = re.compile(r"[\u3000-\u30ff\u3400-\u9fff\uac00-\ud7af\uf900-\ufaff\uff00-\uffef]")
_HANGUL_RE = re.compile(r"[\u1100-\u11ff\u3130-\u318f\uac00-\ud7af]")
_HAN_OR_KANA_RE = re.compile(r"[\u3040-\u30ff\u3400-\u9fff\uf900-\ufaff]")
_ZERO_WIDTH_CHARS = frozenset({"\u200b", "\u200c", "\u200d", "\ufeff", "\u00ad"})
_MIXED_WRAP_TOKEN_RE = re.compile(
    r"[\u3000-\u30ff\u3400-\u9fff\uac00-\ud7af\uf900-\ufaff\uff00-\uffef]"
    r"|[^\s\u3000-\u30ff\u3400-\u9fff\uac00-\ud7af\uf900-\ufaff\uff00-\uffef]+"
    r"|\s+"
)


def _needs_cjk_font(text: str) -> bool:
    return bool(_CJK_RE.search(text or ""))


def _needs_hangul_font(text: str) -> bool:
    return bool(_HANGUL_RE.search(text or ""))


@lru_cache(maxsize=4096)
def _font_supports_glyph(font_path: str, probe_char: str) -> bool:
    """Return True when ``font_path`` renders a real (non-.notdef) glyph for ``probe_char``."""
    from PIL import Image, ImageDraw, ImageFont

    try:
        font = ImageFont.truetype(font_path, 20)
    except (OSError, ValueError):
        return False

    def _render(ch: str) -> bytes:
        img = Image.new("L", (28, 28), 0)
        ImageDraw.Draw(img).text((2, 2), ch, font=font, fill=255)
        return img.tobytes()

    notdef = _render("\U0010ffff")
    glyph = _render(probe_char)
    return glyph != notdef and any(glyph)


def _visible_unique_chars(text: str) -> list[str]:
    seen: set[str] = set()
    chars: list[str] = []
    for ch in text or "":
        if ch.isspace() or ch in _ZERO_WIDTH_CHARS or ch in seen:
            continue
        seen.add(ch)
        chars.append(ch)
    return chars


def _font_supports_text(font_path: str, text: str) -> bool:
    """Return True when ``font_path`` has real glyphs for every visible character in ``text``."""
    return all(_font_supports_glyph(font_path, ch) for ch in _visible_unique_chars(text))


def _normalize_font_token(value: str | None) -> str:
    return "".join(c for c in (value or "").lower() if c.isalnum())


@lru_cache(maxsize=1)
def _discover_fonts() -> dict[str, str]:
    from PIL import ImageFont

    roots = [
        Path.home() / "Library/Fonts",
        Path("/Library/Fonts"),
        Path("/System/Library/Fonts"),
        Path("/System/Library/Fonts/Supplemental"),
    ]
    fonts: dict[str, str] = {}
    for root in roots:
        if not root.is_dir():
            continue
        for path in sorted(root.iterdir()):
            if path.suffix.lower() not in {".ttf", ".ttc", ".otf"}:
                continue
            try:
                family, variant = ImageFont.truetype(str(path), 20).getname()
                token = _normalize_font_token(family)
                if token not in fonts or (variant or "").lower() in {
                    "regular",
                    "normal",
                    "book",
                    "w3",
                    "medium",
                }:
                    fonts[token] = str(path)
            except (OSError, ValueError):
                continue
    return fonts


def _subtitle_rows(
    candidate: dict[str, Any],
    layout: dict[str, Any],
    project_id: str,
) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    db = get_db()
    try:
        rows = [
            dict(row)
            for row in db.execute(
                """SELECT * FROM segments
                    WHERE project_id=? AND end>? AND start<?
                    ORDER BY idx""",
                (project_id, candidate["start"], candidate["end"]),
            ).fetchall()
        ]
        style_row = db.execute(
            "SELECT settings_json FROM project_styles WHERE project_id=?", (project_id,)
        ).fetchone()
    finally:
        db.close()
    shifted = []
    duration = float(candidate["end"]) - float(candidate["start"])
    for row in rows:
        row["start"] = max(0, float(row["start"]) - float(candidate["start"]))
        row["end"] = min(duration, float(row["end"]) - float(candidate["start"]))
        if row["end"] > row["start"]:
            shifted.append(row)
    style = json.loads(style_row["settings_json"]) if style_row else {}
    style.update(layout.get("style") or {})
    return shifted, style


_CJK_FALLBACK_TOKENS = (
    "pingfangsc",
    "pingfangtc",
    "hiraginosansgb",
    "heitisc",
    "heititc",
    "stheiti",
    "arialunicodems",
    "arialunicode",
    "notosanscjksc",
    "notosanscjk",
    "sourcehansanssc",
    "songtisc",
    "applesdgothicneo",
)
_HANGUL_FALLBACK_TOKENS = (
    "applesdgothicneo",
    "arialunicodems",
    "arialunicode",
    "notosanscjkkr",
    "notosanskr",
)
_LATIN_FALLBACK_TOKENS = ("helveticaneue", "arial", "helvetica", "arialunicodems")


@lru_cache(maxsize=64)
def _font_path(font_family: str, needs_cjk: bool, needs_hangul: bool = False) -> str:
    # Match actual font families, never a substring (Inter used to match SignPainter).
    requested = [
        token
        for value in (font_family or "").split(",")
        if (token := _normalize_font_token(value.strip().strip("\"'")))
    ]
    fonts = _discover_fonts()

    if needs_cjk:
        probes = ("한",) if needs_hangul else ("中", "简")
        cjk_fallbacks = (
            list(_HANGUL_FALLBACK_TOKENS) if needs_hangul else []
        ) + list(_CJK_FALLBACK_TOKENS)
        # Honor requested family first ONLY when it actually has the needed CJK glyphs;
        # never pick a Latin-only font like Arial.ttf ahead of CJK fonts.
        for token in requested:
            path_str = fonts.get(token)
            if path_str and all(_font_supports_glyph(path_str, ch) for ch in probes):
                return path_str
        for token in cjk_fallbacks:
            path_str = fonts.get(token)
            if path_str and all(_font_supports_glyph(path_str, ch) for ch in probes):
                return path_str
        for path_str in fonts.values():
            if all(_font_supports_glyph(path_str, ch) for ch in probes):
                return path_str

    candidates = requested + list(_LATIN_FALLBACK_TOKENS)
    for token in candidates:
        if token in fonts:
            return fonts[token]
    raise RuntimeError("找不到可用的字幕字体，请安装 Arial 或系统黑体")


def _select_font_for_text(font_family: str, text: str) -> str:
    """Pick the highest-priority font covering every visible glyph in ``text``.

    Selecting per track/line guarantees bilingual Simplified Chinese + Korean/Japanese
    subtitles use native ZH/KO fonts (and ``Arial Unicode`` on mixed single lines)
    without rendering Simplified Chinese characters as tofu boxes.
    """
    needs_cjk = _needs_cjk_font(text)
    needs_hangul = _needs_hangul_font(text)
    if not needs_cjk:
        return _font_path(font_family, False, False)

    fonts = _discover_fonts()
    requested = [
        token
        for value in (font_family or "").split(",")
        if (token := _normalize_font_token(value.strip().strip("\"'")))
    ]
    has_han_or_kana = bool(_HAN_OR_KANA_RE.search(text or ""))
    if needs_hangul and has_han_or_kana:
        # Mixed Hangul + Han/Kana on one line: AppleSDGothicNeo covers JA/KO/Hanja,
        # while Arial Unicode covers Simplified Chinese + Hangul together.
        ordered_tokens = (
            requested
            + ["applesdgothicneo", "arialunicodems", "arialunicode", "notosanscjkkr", "notosanscjk"]
            + list(_CJK_FALLBACK_TOKENS)
        )
    elif needs_hangul:
        ordered_tokens = requested + list(_HANGUL_FALLBACK_TOKENS) + list(_CJK_FALLBACK_TOKENS)
    else:
        ordered_tokens = requested + list(_CJK_FALLBACK_TOKENS)

    seen_paths: set[str] = set()
    candidate_paths: list[str] = []
    for token in ordered_tokens:
        path_str = fonts.get(token)
        if path_str and path_str not in seen_paths:
            seen_paths.add(path_str)
            candidate_paths.append(path_str)

    chars = _visible_unique_chars(text)
    if not chars:
        return _font_path(font_family, needs_cjk, needs_hangul)

    for path_str in candidate_paths:
        if all(_font_supports_glyph(path_str, ch) for ch in chars):
            return path_str

    for path_str in fonts.values():
        if path_str not in seen_paths and all(_font_supports_glyph(path_str, ch) for ch in chars):
            return path_str

    # Best-effort fallback if the line contains a rare glyph absent from all installed fonts.
    if candidate_paths:
        return max(
            candidate_paths,
            key=lambda path_str: sum(1 for ch in chars if _font_supports_glyph(path_str, ch)),
        )
    return _font_path(font_family, needs_cjk, needs_hangul)


def _hex_rgba(value: Any, fallback: str, alpha: int = 255) -> tuple[int, int, int, int]:
    raw = str(value or fallback).strip().lstrip("#")
    try:
        return int(raw[0:2], 16), int(raw[2:4], 16), int(raw[4:6], 16), alpha
    except (ValueError, IndexError):
        default = fallback.lstrip("#")
        return int(default[0:2], 16), int(default[2:4], 16), int(default[4:6], 16), alpha


def _wrap_caption(draw: Any, text: str, font: Any, maximum: float) -> list[str]:
    text = " ".join(str(text or "").split())
    if not text:
        return []
    tokens = _MIXED_WRAP_TOKEN_RE.findall(text)
    if not tokens:
        return [text]
    lines: list[str] = []
    current = ""
    for token in tokens:
        if token.isspace():
            if current and not current.endswith(" "):
                candidate = f"{current} "
                if draw.textlength(candidate, font=font) <= maximum:
                    current = candidate
            continue
        candidate = f"{current}{token}"
        if current.strip() and draw.textlength(candidate.rstrip(), font=font) > maximum:
            lines.append(current.rstrip())
            current = token
        else:
            current = candidate
    if current.strip():
        lines.append(current.rstrip())
    return lines


def _subtitle_overlay_paths(
    task_id: str,
    candidate: dict[str, Any],
    layout: dict[str, Any],
    project_id: str,
) -> list[dict[str, Any]]:
    """Pre-render captions when the bundled FFmpeg has no libass filter."""
    mode = layout["subtitle_mode"]
    if mode == "off":
        return []
    try:
        from PIL import Image, ImageDraw, ImageFont
    except ImportError as exc:
        raise ClipError(
            "短片字幕渲染组件缺失",
            error_code="CLIP_SUBTITLE_RUNTIME_MISSING",
            recoverable=False,
        ) from exc
    rows, style = _subtitle_rows(candidate, layout, project_id)
    render_size = layout.get("render_size")
    width, height = (
        (int(render_size[0]), int(render_size[1]))
        if isinstance(render_size, (list, tuple)) and len(render_size) == 2
        else ASPECT_DIMENSIONS[layout["aspect_ratio"]]
    )
    ref_height = style.get("referenceHeight") or style.get("_play_res_y")
    if ref_height:
        scale = height / max(1.0, float(ref_height))
        default_original_size = 17.0
    elif render_size:
        scale = height / 360.0
        default_original_size = 16.0
    else:
        scale = min(width, height) / 1080.0
        default_original_size = 46.0
    raw_original_size = float(
        style.get("originalFontSize") or style.get("fontSize") or default_original_size
    )
    raw_translated_size = float(
        style.get("translatedFontSize") or raw_original_size * 0.82
    )
    original_size = max(16, round(raw_original_size * scale))
    translated_size = max(14, round(raw_translated_size * scale))
    font_family = str(style.get("fontFamily") or "PingFang SC, Hiragino Sans GB, Arial")
    vertical_position = max(2, min(99, float(style.get("verticalPosition", 88))))
    margin_v_raw = style.get("marginV")
    margin = max(round(height * 0.04), 24)
    maximum_width = min(
        width - margin * 2, width * max(0.2, min(1, float(style.get("maxWidth", 85)) / 100))
    )
    background_mode = str(style.get("backgroundMode") or "none")
    raw_opacity = style.get("backgroundOpacity")
    bg_alpha: int | None = None
    if raw_opacity is not None:
        try:
            opacity_val = max(0.0, min(1.0, float(raw_opacity)))
        except (TypeError, ValueError):
            opacity_val = 0.0
        if opacity_val <= 0.01:
            background_mode = "none"
            bg_alpha = 0
        else:
            if background_mode not in {"black", "white"}:
                background_mode = "black"
            bg_alpha = max(1, min(255, round(opacity_val * 255)))
    shadow = bool(style.get("shadow", True))
    primary_language = str(
        layout.get("primary_language") or style.get("primaryLanguage") or "original"
    ).lower()
    assets: list[dict[str, Any]] = []
    for row in rows:
        original = str(row.get("clean_text") or row.get("raw_text") or "")
        translated = str(row.get("translated_text") or "")
        lines: list[tuple[str, str]] = []
        if mode == "translated":
            lines.append(("primary", translated or original))
        elif mode == "bilingual" and translated:
            if primary_language == "translated":
                lines.extend((("primary", translated), ("secondary", original)))
            else:
                lines.extend((("primary", original), ("secondary", translated)))
        else:
            lines.append(("primary", original))
        canvas = Image.new("RGBA", (width, height), (0, 0, 0, 0))
        draw = ImageDraw.Draw(canvas)
        fitted_original, fitted_translated = original_size, translated_size
        rendered: list[tuple[str, str, Any]] = []
        dimensions: list[tuple[float, float, float, float]] = []
        maximum_height = height * (0.48 if height > width else 0.45)
        maximum_lines = 5 if height > width else 4
        # Select font per track so bilingual Simplified Chinese + Korean/Japanese never
        # forces a Korean-only font onto Simplified Chinese glyphs.
        track_fonts = [
            (kind, text, _select_font_for_text(font_family, text))
            for kind, text in lines
        ]
        has_box = background_mode in {"black", "white"} and (bg_alpha is None or bg_alpha > 0)
        font_cache: dict[tuple[str, int], Any] = {}
        while True:
            rendered = []
            for kind, text, track_font_path in track_fonts:
                size = fitted_translated if kind == "secondary" else fitted_original
                cache_key = (track_font_path, size)
                font = font_cache.get(cache_key)
                if font is None:
                    font = ImageFont.truetype(track_font_path, size)
                    font_cache[cache_key] = font
                for wrapped in _wrap_caption(draw, text, font, maximum_width):
                    line_font_path = _select_font_for_text(font_family, wrapped)
                    line_key = (line_font_path, size)
                    line_font = font_cache.get(line_key)
                    if line_font is None:
                        line_font = ImageFont.truetype(line_font_path, size)
                        font_cache[line_key] = line_font
                    rendered.append((kind, wrapped, line_font))
            spacing = max(5, round(fitted_original * 0.2))
            dimensions = [
                draw.textbbox(
                    (0, 0),
                    text,
                    font=font,
                    stroke_width=0 if has_box else max(1, round(font.size * 0.055)),
                )
                for _kind, text, font in rendered
            ]
            measured_height = sum(box[3] - box[1] for box in dimensions) + spacing * max(
                0, len(rendered) - 1
            )
            if (
                measured_height <= maximum_height and len(rendered) <= maximum_lines
            ) or fitted_original <= 16:
                break
            fitted_original = max(16, round(fitted_original * 0.88))
            fitted_translated = max(14, round(fitted_translated * 0.88))
        if not rendered:
            continue
        total_height = sum(box[3] - box[1] for box in dimensions) + spacing * (len(rendered) - 1)
        pad_x = max(14, round(fitted_original * 0.45)) if has_box else 0
        pad_y = max(8, round(fitted_original * 0.28)) if has_box else 0
        if margin_v_raw is not None:
            margin_v_px = max(0, round(float(margin_v_raw) * scale))
            top = height - margin_v_px - total_height - pad_y
            top = max(margin, min(height - total_height - pad_y - 4, top))
        else:
            top = min(
                height - margin - total_height - pad_y,
                vertical_position / 100 * (height - total_height),
            )
            top = max(margin, top)
        if has_box:
            widest = max(box[2] - box[0] for box in dimensions)
            alpha_val = (
                bg_alpha
                if bg_alpha is not None
                else (218 if background_mode == "white" else 205)
            )
            fill = (
                (255, 255, 255, alpha_val)
                if background_mode == "white"
                else (0, 0, 0, alpha_val)
            )
            radius = max(8, round(fitted_original * 0.3))
            draw.rounded_rectangle(
                (
                    (width - widest) / 2 - pad_x,
                    top - pad_y,
                    (width + widest) / 2 + pad_x,
                    top + total_height + pad_y,
                ),
                radius=radius,
                fill=fill,
            )
        cursor = top
        for (kind, text, font), box in zip(rendered, dimensions, strict=True):
            line_width = box[2] - box[0]
            line_height = box[3] - box[1]
            color = _hex_rgba(
                style.get("translatedTextColor")
                if (kind == "secondary" and primary_language == "original")
                or (kind == "primary" and primary_language == "translated")
                else style.get("originalTextColor") or style.get("textColor"),
                "#e0e0e0" if kind == "secondary" else "#ffffff",
            )
            x_pos = (width - line_width) / 2
            y_pos = cursor - box[1]
            if shadow:
                shadow_offset = max(1, round(font.size * 0.045))
                draw.text(
                    (x_pos + shadow_offset, y_pos + shadow_offset),
                    text,
                    font=font,
                    fill=(0, 0, 0, 175),
                )
            stroke_width = 0 if has_box else max(1, round(font.size * 0.055))
            draw.text(
                (x_pos, y_pos),
                text,
                font=font,
                fill=color,
                stroke_width=stroke_width,
                stroke_fill=(0, 0, 0, 225) if stroke_width > 0 else (0, 0, 0, 0),
            )
            cursor += line_height + spacing
        path = Path(tempfile.gettempdir()) / (
            f"subtitle-factory-clip-{task_id}-{candidate['id']}-"
            f"{layout['aspect_ratio'].replace(':', 'x')}-{row['idx']}.tiff"
        )
        canvas.save(path, format="TIFF", compression="tiff_lzw")
        assets.append({"path": str(path), "start": row["start"], "end": row["end"]})
    return assets


def _filter_graph(
    width: int,
    height: int,
    layout: dict[str, Any],
    subtitle_path: str | None,
    subtitle_overlays: list[dict[str, Any]] | None = None,
) -> str:
    if layout["composition"] == "passthrough":
        graph = "[0:v]null[base]"
    elif layout["composition"] == "blur":
        graph = (
            f"[0:v]split=2[bg][fg];"
            f"[bg]scale={width}:{height}:force_original_aspect_ratio=increase,"
            f"crop={width}:{height},gblur=sigma=24:steps=2[bg2];"
            f"[fg]scale={width}:{height}:force_original_aspect_ratio=decrease[fg2];"
            f"[bg2][fg2]overlay=(W-w)/2:(H-h)/2[base]"
        )
    else:
        x = max(0, min(1, float(layout["focal_x"])))
        y = max(0, min(1, float(layout["focal_y"])))
        graph = (
            f"[0:v]scale={width}:{height}:force_original_aspect_ratio=increase,"
            f"crop={width}:{height}:x='max(0,(in_w-out_w)*{x:.4f})':"
            f"y='max(0,(in_h-out_h)*{y:.4f})'[base]"
        )
    if subtitle_path:
        escaped = subtitle_path.replace("\\", "\\\\").replace(":", "\\:").replace("'", "'\\''")
        graph += f";[base]subtitles=filename='{escaped}'[v]"
    elif subtitle_overlays:
        previous = "base"
        for index, overlay in enumerate(subtitle_overlays):
            escaped = (
                str(overlay["path"])
                .replace("\\", "\\\\")
                .replace(":", "\\:")
                .replace("'", "'\\''")
            )
            output = "v" if index == len(subtitle_overlays) - 1 else f"caption{index}"
            graph += (
                f";movie=filename='{escaped}',format=rgba[subtitle{index}];"
                f"[{previous}][subtitle{index}]overlay=0:0:eof_action=repeat:shortest=0:"
                f"enable='between(t,{float(overlay['start']):.3f},{float(overlay['end']):.3f})'[{output}]"
            )
            previous = output
    else:
        graph += ";[base]null[v]"
    return graph

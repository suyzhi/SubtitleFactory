"""
字幕工厂 - AI 字幕翻译服务

调用 LLM API 将字幕翻译为目标语言。
严格保持时间轴不变，翻译自然且适合字幕显示。
"""

import json
import logging
import re
import time
import uuid
from concurrent.futures import ThreadPoolExecutor, as_completed

from ..models.database import get_db
from ..utils.task_manager import TaskCancelled, task_manager
from .ai_providers import (
    AIProviderRequestError,
    assigned_provider,
    prepare_chat_payload,
    raise_for_provider_status,
)
from .editor import SEGMENT_COLUMNS
from .subtitle_cleaner import AIOutputLengthError, _validate_batch_results
from .terminology import (
    exact_memory,
    relevant_terms,
    remember_translation,
    term_source_pattern,
    translation_satisfies_terms,
)

logger = logging.getLogger(__name__)


def translate_subtitles(task_id: str, project_id: str, target_language: str = "zh", provider_id: str | None = None, model: str | None = None):
    """
    翻译项目字幕。
    使用 clean_text（如果有）否则用 raw_text。
    结果写入 translated_text。
    """
    db = get_db()
    rows = db.execute(
        """SELECT id, idx, raw_text, clean_text FROM segments
           WHERE project_id = ? AND locked = 0 ORDER BY idx""",
        (project_id,)
    ).fetchall()
    project = db.execute("SELECT language,edit_revision FROM projects WHERE id=?", (project_id,)).fetchone()
    db.close()

    if not rows:
        logger.info("[Translator] 没有需要翻译的字幕")
        task_manager.add_log(task_id, "info", "translating", "没有需要翻译的字幕")
        return []

    source_language = (project["language"] if project else "auto") or "auto"
    base_revision = int(project["edit_revision"] or 0) if project else 0
    all_source_texts = [(row["clean_text"] or row["raw_text"] or "") for row in rows]
    terms = relevant_terms(project_id, all_source_texts)
    prefilled_results = []
    pending_rows = []
    for row in rows:
        source_text = row["clean_text"] if row["clean_text"] else row["raw_text"]
        remembered = exact_memory(
            source_text, source_language, target_language, confirmed_only=True
        )
        if remembered and translation_satisfies_terms(source_text, remembered, terms):
            prefilled_results.append({"id": str(row["idx"]), "translated_text": remembered})
        else:
            pending_rows.append(row)

    term_instruction = ""
    if terms:
        mappings = [
            f"- {item['source_text']} => {item['source_text'] if item['do_not_translate'] else item['target_text']}"
            for item in terms
        ]
        term_instruction = (
            "\n\n【强制术语表】当源字幕中出现以下术语时，译文必须逐字完整使用右侧指定的目标译名，"
            "严禁自行缩写、省略部分汉字、漏翻或改用其他译法（禁止翻译项必须原样保留源词）：\n"
            + "\n".join(mappings)
        )
    terms_fingerprint = [
        {
            "source": item["source_text"],
            "target": item["source_text"] if item["do_not_translate"] else item["target_text"],
            "do_not_translate": bool(item["do_not_translate"]),
            "case_sensitive": bool(item["case_sensitive"]),
            "whole_word": bool(item["whole_word"]),
        }
        for item in terms
    ]

    ai = (
        assigned_provider("translate", provider_id, model)
        if pending_rows
        else {"provider": "translation-memory", "model": "exact", "base_url": "", "api_key": ""}
    )

    system_prompt = f"""你是专业视频字幕翻译助手。请把字幕翻译成目标语言。

目标语言：{target_language}

规则：
* 保持原意。
* 不要总结。
* 不要扩写。
* 不要加入解释。
* 先理解相邻字幕提供的上下文，再翻译当前字幕；保持人名、术语、语气和代词指代前后一致。
* context_before 与 context_after 只用于理解，不要翻译输出；只返回 items 中的 id。
* 翻译要自然，适合字幕显示。
* 每条字幕尽量简短。
* 必须保持输入数量不变。
* 必须按原 id 返回。
* 只返回 JSON 数组。

输入格式：
{{"context_before": [...], "items": [{{"id": "1", "text": "..."}}], "context_after": [...]}}

输出格式：
[{{"id": "1", "translated_text": "..."}}]{term_instruction}"""

    all_segments = []
    for r in pending_rows:
        source_text = r["clean_text"] if r["clean_text"] else r["raw_text"]
        all_segments.append({"id": str(r["idx"]), "text": source_text})

    total = len(all_segments)
    logger.info(f"[Translator] 开始翻译 {total} 条字幕 -> {target_language}")
    task_manager.add_log(
        task_id, "info", "translating",
        f"开始翻译 {total} 条字幕", detail=f"目标语言: {target_language}"
    )

    # 40 条一批，并额外附带前后各 3 条上下文。相比逐句翻译能显著改善
    # 指代和术语一致性，又不会明显增加 API 调用次数或响应长度。
    batch_size = 40
    all_results = list(prefilled_results)
    failed_batches = 0
    retry_count = 0
    total_batches = (total + batch_size - 1) // batch_size

    batches=[all_segments[i:i+batch_size] for i in range(0,total,batch_size)]
    def process(current_batch:int,batch:list):
        start=(current_batch-1)*batch_size
        before=all_segments[max(0,start-3):start]; after=all_segments[start+len(batch):start+len(batch)+3]
        fingerprint=json.dumps(
            {
                "items": batch,
                "target_language": target_language,
                "provider": ai["provider"],
                "model": ai["model"],
                "thinking_enabled": bool(ai.get("thinking_enabled")),
                "terms": terms_fingerprint,
            },
            ensure_ascii=False,
            sort_keys=True,
        )
        db=get_db();cached=db.execute("SELECT result_json FROM ai_batch_results WHERE project_id=? AND operation='translate' AND input_fingerprint=? AND status='success' ORDER BY updated_at DESC LIMIT 1",(project_id,fingerprint)).fetchone()
        if cached:
            try: result=json.loads(cached['result_json']);db.close();return current_batch,result,None
            except (TypeError,ValueError,json.JSONDecodeError): pass
        db.execute("INSERT OR REPLACE INTO ai_batch_results (task_id,project_id,operation,batch_index,input_fingerprint,status,result_json,attempts,error,updated_at) VALUES (?,?,?,?,?,'running','[]',0,'',datetime('now','localtime'))",(task_id,project_id,'translate',current_batch,fingerprint));db.commit();db.close()
        try:
            result=_call_llm_translate(batch,system_prompt,ai,before,after,task_id=task_id)
            if terms:
                result = _enforce_glossary_adherence(
                    batch, result, terms, system_prompt, ai, before, after, task_id=task_id
                )
            db=get_db();db.execute("UPDATE ai_batch_results SET status='success',result_json=?,attempts=3,updated_at=datetime('now','localtime') WHERE task_id=? AND batch_index=?",(json.dumps(result,ensure_ascii=False),task_id,current_batch));db.commit();db.close()
            return current_batch,result,None
        except Exception as exc:
            db=get_db();db.execute("UPDATE ai_batch_results SET status='failed',attempts=3,error=?,updated_at=datetime('now','localtime') WHERE task_id=? AND batch_index=?",(str(exc)[:500],task_id,current_batch));db.commit();db.close()
            return current_batch,[],exc
    completed={}
    with ThreadPoolExecutor(max_workers=2,thread_name_prefix='subtitle-translate') as executor:
        futures=[executor.submit(process,index,batch) for index,batch in enumerate(batches,1)]
        for done,future in enumerate(as_completed(futures),1):
            task_manager.checkpoint(task_id); current_batch,result,error=future.result();completed[current_batch]=result
            if error:
                failed_batches+=1;task_manager.add_log(task_id,'warning','translating',f'第 {current_batch}/{total_batches} 批翻译失败',detail=str(error),suggestion='可重新执行 AI 翻译，已完成批次将自动复用缓存')
            task_manager.update_task(task_id,step='translating',progress=5+done/max(total_batches,1)*90,message=f'已完成 {done}/{total_batches} 个翻译批次',details={'target_language':target_language,'total_segments':total,'total_batches':total_batches,'failed_batches':failed_batches,'ai_provider':ai['provider'],'ai_model':ai['model']})
    for index in range(1,total_batches+1): all_results.extend(completed.get(index,[]))

    # Write only after all calls have reached a safe checkpoint. The transaction
    # rolls back if cancellation arrives while results are being applied.
    task_manager.checkpoint(task_id)
    db = get_db()
    updated = 0
    memory_records = []
    rows_by_index = {int(row["idx"]): row for row in rows}
    try:
        db.execute("BEGIN IMMEDIATE")
        current_revision = int(db.execute("SELECT edit_revision FROM projects WHERE id=?", (project_id,)).fetchone()[0] or 0)
        if current_revision != base_revision:
            error = RuntimeError("翻译期间字幕已被编辑；AI 结果未覆盖当前内容")
            error.error_code = "EDIT_REVISION_CONFLICT"; error.recoverable = True
            error.available_actions = ["retry"]
            raise error
        before_rows = [dict(row) for row in db.execute("SELECT * FROM segments WHERE project_id=? ORDER BY idx", (project_id,))]
        before = [{column: row.get(column) for column in SEGMENT_COLUMNS} for row in before_rows]
        for item_index, item in enumerate(all_results):
            if item_index % 20 == 0:
                task_manager.checkpoint(task_id)
            try:
                idx = int(item["id"])
                translated = item.get("translated_text", "")
                db.execute(
                    "UPDATE segments SET translated_text = ?, source_stage = 'translated' WHERE project_id = ? AND idx = ?",
                    (translated, project_id, idx)
                )
                updated += 1
                source_row = rows_by_index.get(idx)
                if source_row:
                    memory_records.append((
                        source_row["clean_text"] or source_row["raw_text"] or "",
                        translated,
                        "memory" if item in prefilled_results else "machine",
                    ))
            except (ValueError, KeyError):
                logger.warning(f"[Translator] 跳过无效结果: {item}")
        task_manager.checkpoint(task_id)
        after_rows = [dict(row) for row in db.execute("SELECT * FROM segments WHERE project_id=? ORDER BY idx", (project_id,))]
        after = [{column: row.get(column) for column in SEGMENT_COLUMNS} for row in after_rows]
        operation_id = str(uuid.uuid4()); next_revision = base_revision + 1
        db.execute("DELETE FROM edit_operations WHERE project_id=? AND undone=1", (project_id,))
        db.execute(
            """INSERT INTO edit_operations(id,project_id,operation,before_json,after_json,base_revision,result_revision,undone,created_at)
               VALUES (?,?,?,?,?,?,?,0,datetime('now','localtime'))""",
            (operation_id, project_id, "ai_translate", json.dumps(before, ensure_ascii=False), json.dumps(after, ensure_ascii=False), base_revision, next_revision),
        )
        db.execute("UPDATE projects SET edit_revision=?,updated_at=datetime('now','localtime') WHERE id=?", (next_revision, project_id))
        db.execute("""DELETE FROM edit_operations WHERE id IN (
            SELECT id FROM edit_operations WHERE project_id=? AND undone=0
            ORDER BY result_revision DESC LIMIT -1 OFFSET 500)""", (project_id,))
        db.commit()
    except Exception:
        db.rollback()
        raise
    finally:
        db.close()

    for source_text, translated, origin in memory_records:
        remember_translation(
            source_text, translated, source_language, target_language, origin=origin,
        )

    logger.info(f"[Translator] 翻译完成: 更新 {updated} 条")
    task_manager.update_task(
        task_id, step="translate_done", progress=100,
        status="partial" if failed_batches else "running",
        message=f"翻译完成, 更新 {updated} 条" if not failed_batches else f"翻译部分完成，{failed_batches} 个批次失败",
        details={
            "target_language": target_language,
            "total_segments": total,
            "batch_size": batch_size,
            "total_batches": total_batches,
            "processed_segments": updated,
            "failed_batches": failed_batches,
            "retry_count": retry_count,
        }
    )
    task_manager.add_log(
        task_id, "info", "translating", "翻译全部完成",
        detail=f"目标语言: {target_language}, 更新 {updated}/{total} 条, 失败批次: {failed_batches}"
    )

    return all_results


def _enforce_glossary_adherence(
    batch: list[dict],
    results: list[dict],
    terms: list[dict],
    system_prompt: str,
    ai: dict,
    context_before: list | None = None,
    context_after: list | None = None,
    task_id: str | None = None,
) -> list[dict]:
    """Ensure every translated line honors active glossary terms via safe fix + one strict retry."""
    source_by_id = {str(item["id"]): str(item.get("text") or "") for item in batch}
    normalized = [dict(item) for item in results]
    missed_batch: list[dict] = []
    for item in normalized:
        item_id = str(item.get("id") or "")
        src = source_by_id.get(item_id, "")
        tgt = str(item.get("translated_text") or "")
        if not src:
            continue
        # First fix obvious untranslated source words left verbatim when target_text is specified.
        for term in terms:
            if term.get("do_not_translate") or not term.get("target_text"):
                continue
            pat = term_source_pattern(term)
            if pat.search(src) and not re.search(
                re.escape(term["target_text"]),
                tgt,
                0 if term.get("case_sensitive") else re.IGNORECASE,
            ):
                if pat.search(tgt):
                    tgt = pat.sub(lambda _m, rep=term["target_text"]: rep, tgt)
                    item["translated_text"] = tgt
        if not translation_satisfies_terms(src, tgt, terms):
            missed_batch.append({"id": item_id, "text": src})

    if not missed_batch:
        return normalized

    strict_prompt = (
        system_prompt
        + "\n\n【二次校验修正】上一轮输出未完整遵循强制术语表。请逐条重新翻译 items，"
        "确保每条译文都逐字完整包含对应术语表的右侧指定词，禁止简写或漏译。"
    )
    try:
        retried = _call_llm_translate(
            missed_batch, strict_prompt, ai, context_before, context_after, task_id=task_id
        )
        retried_by_id = {str(item["id"]): str(item.get("translated_text") or "") for item in retried}
        for item in normalized:
            item_id = str(item.get("id") or "")
            if item_id in retried_by_id and retried_by_id[item_id]:
                candidate = retried_by_id[item_id]
                if translation_satisfies_terms(source_by_id.get(item_id, ""), candidate, terms):
                    item["translated_text"] = candidate
    except Exception:
        logger.debug("[Translator] 术语二次校验重试未成功，保留首次译文", exc_info=True)
    return normalized


def _call_llm_translate(batch: list, system_prompt: str, ai: dict,
                        context_before: list | None = None, context_after: list | None = None,
                        task_id: str | None = None) -> list:
    """调用 LLM 翻译一批字幕，自动重试一次"""
    import httpx

    headers = {
        "Authorization": f"Bearer {ai['api_key']}",
        "Content-Type": "application/json",
    }
    payload = {
        "model": ai["model"],
        "messages": [
            {"role": "system", "content": system_prompt},
            {"role": "user", "content": json.dumps({
                "context_before": context_before or [],
                "items": batch,
                "context_after": context_after or [],
            }, ensure_ascii=False)}
        ],
        "temperature": 0.1,
        "max_tokens": 4096,
    }
    payload = prepare_chat_payload(ai, payload)

    error: Exception | None = None
    for attempt in range(3):
        if task_id:
            task_manager.checkpoint(task_id)
        try:
            with httpx.Client(timeout=120) as client:
                hook_id = (
                    task_manager.register_cancel_hook(task_id, client.close)
                    if task_id and hasattr(task_manager, "register_cancel_hook")
                    else None
                )
                try:
                    response = client.post(
                        f"{ai['base_url'].rstrip('/')}/chat/completions",
                        headers=headers,
                        json=payload,
                    )
                finally:
                    if task_id and hook_id and hasattr(task_manager, "unregister_cancel_hook"):
                        task_manager.unregister_cancel_hook(task_id, hook_id)
                raise_for_provider_status(response)
                if task_id:
                    task_manager.checkpoint(task_id)
                data = response.json()
                choice = data["choices"][0]
                if choice.get("finish_reason") == "length":
                    raise AIOutputLengthError("AI 翻译达到输出长度上限")
                content = choice["message"]["content"]

            parsed = _extract_json(content)
            if parsed and isinstance(parsed, list):
                return _validate_batch_results(batch, parsed, "translated_text")
            error = ValueError("AI 翻译返回格式不完整")

        except TaskCancelled:
            raise
        except AIProviderRequestError as exc:
            error = exc
            logger.warning(f"[Translator] AI 服务请求失败 (尝试 {attempt + 1}): {exc}")
            if not exc.retryable:
                break
            if attempt < 2:
                time.sleep(2 ** attempt)
        except httpx.RequestError as exc:
            error = exc
            logger.warning(f"[Translator] AI 网络请求失败 (尝试 {attempt + 1}): {exc}")
            if attempt < 2:
                time.sleep(2 ** attempt)
        except Exception as e:
            error = e
            logger.warning(f"[Translator] LLM 调用失败 (尝试 {attempt + 1}): {e}")
            if attempt < 2:
                time.sleep(2 ** attempt)

    raise RuntimeError(f"AI 翻译失败：{error or '返回格式不完整'}") from error


def _extract_json(text: str):
    """从 LLM 回复中提取 JSON"""
    text = text.strip()
    if text.startswith("```"):
        text = text.replace("```json", "").replace("```", "").strip()
    try:
        return json.loads(text)
    except json.JSONDecodeError:
        pass
    try:
        start = text.index("[")
        end = text.rindex("]") + 1
        return json.loads(text[start:end])
    except (ValueError, json.JSONDecodeError):
        return None

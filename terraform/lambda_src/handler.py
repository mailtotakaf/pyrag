import json
import os
import uuid
import base64
from datetime import datetime, timezone
import boto3
import difflib
import logging
from typing import List, Dict, Any
from decimal import Decimal

logger = logging.getLogger()
logger.setLevel(logging.INFO)

s3 = boto3.client("s3")
dynamodb = boto3.resource("dynamodb")

# ====== 環境変数 ======
DDB_TABLE = os.environ.get("DDB_TABLE", "RAG_Inquiries")
S3_BUCKET = os.environ.get("S3_BUCKET")
S3_KEY = os.environ.get("S3_KEY", "kb.json")
ALLOW_ORIGINS = os.environ.get("ALLOW_ORIGINS", "*")

table = dynamodb.Table(DDB_TABLE)

# ====== コンテナ内キャッシュ（コールドスタート後は再利用）======
_KB_CACHE: List[Dict[str, Any]] | None = None
_KB_ETAG: str | None = None

# NGワード
NG_WORDS = {"ファック", "fuck"}  # 必要に応じて拡張

STOPWORDS = {"無料", "有料", "です", "ます", "ですか", "？", "?"}


# ストップワード除去（“無料”だけでマッチしない）
def _tokenize(text: str) -> List[str]:
    t = text.lower()
    seps = " \t\r\n.,!?;:()（）「」『』【】[]{}、。・/\\-_+＝=|"
    for ch in seps:
        t = t.replace(ch, " ")
    toks = [w for w in t.split(" ") if w]
    # ★ 追加：ストップワード/一文字を除外
    toks = [w for w in toks if w not in STOPWORDS and len(w) > 1]
    return toks


def _contains_ng(text: str) -> bool:
    t = text.lower()
    return any(w in t for w in NG_WORDS)


def _load_kb_from_s3(force: bool = False) -> List[Dict[str, Any]]:
    """S3 から kb.json をロード。ETag を見て変更時のみ再取得。"""
    global _KB_CACHE, _KB_ETAG
    if _KB_CACHE is not None and not force:
        return _KB_CACHE

    head = s3.head_object(Bucket=S3_BUCKET, Key=S3_KEY)
    etag = head.get("ETag")
    if _KB_CACHE is not None and _KB_ETAG == etag:
        return _KB_CACHE

    obj = s3.get_object(Bucket=S3_BUCKET, Key=S3_KEY)
    body = obj["Body"].read().decode("utf-8")
    data = json.loads(body)

    kb: List[Dict[str, Any]] = []
    for item in data:
        if "q" in item and "a" in item:
            kb.append({"q": str(item["q"]), "a": str(item["a"]), "tags": item.get("tags", [])})

    _KB_CACHE = kb
    _KB_ETAG = etag
    logger.info(f"KB loaded: {len(kb)} items (etag={etag})")
    return kb


def _score_question(user_q: str, kb_q: str) -> float:
    ratio = difflib.SequenceMatcher(None, user_q, kb_q).ratio()
    u = set(_tokenize(user_q))
    k = set(_tokenize(kb_q))
    overlap = len(u & k)

    # ★ 追加：1語しか重ならない（例:「無料」だけ）は即0点
    if overlap < 2:
        return 0.0

    if not u or not k:
        jacc = 0.0
    else:
        inter = overlap
        union = len(u | k)
        jacc = inter / union

    return 0.7 * ratio + 0.3 * jacc


def _find_best_answer(user_q: str, kb: List[Dict[str, Any]]) -> Dict[str, Any]:
    best = None
    best_score = -1.0
    for i, item in enumerate(kb):
        score = _score_question(user_q, item["q"])
        if score > best_score:
            best_score = score
            best = {"index": i, "q": item["q"], "a": item["a"], "tags": item.get("tags", []), "score": score}
    return best or {"index": -1, "q": "", "a": "", "tags": [], "score": 0.0}


def _needs_handoff(conf: float) -> bool:
    return conf < 0.62


def _put_log_to_ddb(payload: Dict[str, Any]) -> None:
    table.put_item(Item=payload)


def _json_response(body: Dict[str, Any], status_code: int = 200) -> Dict[str, Any]:
    return {
        "statusCode": status_code,
        "headers": {
            "Content-Type": "application/json; charset=utf-8",
            "Access-Control-Allow-Origin": ALLOW_ORIGINS,
            "Access-Control-Allow-Headers": "Content-Type,Authorization",
            "Access-Control-Allow-Methods": "OPTIONS,POST",
        },
        "body": json.dumps(body, ensure_ascii=False),
    }


# DDB 互換に再帰変換（float→Decimal / 配列・辞書も辿る）
def _to_ddb(obj):
    if isinstance(obj, float):
        return Decimal(str(obj))
    if isinstance(obj, dict):
        return {k: _to_ddb(v) for k, v in obj.items()}
    if isinstance(obj, list):
        return [_to_ddb(v) for v in obj]
    return obj


def handler(event, context):
    try:
        # HTTP API v2 / REST 両対応の method 取得
        method = (
            event.get("requestContext", {}).get("http", {}).get("method")
            or event.get("httpMethod") or ""
        ).upper()
        if method == "OPTIONS":
            return _json_response({}, 200)

        # 入力パース
        body = event.get("body") or "{}"
        if event.get("isBase64Encoded"):
            body = base64.b64decode(body).decode("utf-8")
        data = json.loads(body)

        session_id = data.get("session_id") or str(uuid.uuid4())
        user_message = (data.get("user_message") or "").strip()
        metadata = data.get("metadata") or {}

        if not user_message:
            return _json_response({"error": "user_message is required"}, 400)
        
            if _contains_ng(user_message):
                answer_text = "不適切な表現が含まれています。内容を言い換えてご質問ください。"
                now = datetime.now(timezone.utc).isoformat()
                item = {
                    "id": str(uuid.uuid4()),
                    "session_id": session_id,
                    "timestamp": now,
                    "user_message": user_message,
                    "answer": answer_text,
                    "confidence": 0.0,
                    "needs_handoff": True,
                    "source_index": -1,
                    "source_q": "",
                    "tags": ["profanity"],
                    "metadata": metadata,
                }
                _put_log_to_ddb(_to_ddb(item))
                return _json_response({
                    "answer": answer_text,
                    "confidence": 0.0,
                    "needs_handoff": True,
                    "source": {"q": "", "index": -1, "tags": ["profanity"]},
                    "session_id": session_id,
                }, 200)

        kb = _load_kb_from_s3()
        best = _find_best_answer(user_message, kb)

        # 返却用は float、DDB 用は Decimal に
        confidence_float = round(float(best["score"]), 4)
        handoff = _needs_handoff(confidence_float)

        fallback = (
            "ご質問ありがとうございます。内容を確認のうえ担当者からご連絡いたします。"
            "営業時間外の場合は翌営業日の対応となる場合がございます。"
        )

        if not handoff and best["a"]:
            answer_text = best["a"]
            source_q = best.get("q", "")
            source_index = best.get("index", -1)
            source_tags = best.get("tags", [])
        else:
            answer_text = fallback
            # フォールバック時は source を空にする
            source_q = ""
            source_index = -1
            source_tags = []

        now = datetime.now(timezone.utc).isoformat()
        item = {
            "id": str(uuid.uuid4()),
            "session_id": session_id,
            "timestamp": now,
            "user_message": user_message,
            "answer": answer_text,
            "confidence": confidence_float,
            "needs_handoff": handoff,
            "source_index": source_index,
            "source_q": source_q,
            "tags": source_tags,
            "metadata": metadata,
        }

        _put_log_to_ddb(_to_ddb(item))

        resp = {
            "answer": answer_text,
            "confidence": confidence_float,
            "needs_handoff": handoff,
            "source": {"q": source_q, "index": source_index, "tags": source_tags},
            "session_id": session_id,
        }

        return _json_response(resp, 200)

    except Exception as e:
        logger.exception("Error in handler")
        return _json_response({"error": str(e)}, 500)

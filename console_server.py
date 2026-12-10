#!/usr/bin/env python3
"""Asari AI Registration Console local HTTP server."""

from __future__ import annotations

import argparse
import csv
import io
import json
import os
import re
import secrets
import tempfile
import threading
import time
import urllib.parse
import uuid
import webbrowser
from collections import deque
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

import requests

FIREBASE_API_KEY = "AIzaSyC8VPCQ94cqTlHbo3_u2ZXYgegwOTAnSwA"
USER_AGENT = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
    "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
)

DEFAULT_CONFIG: dict[str, Any] = {
    "referral_codes": ["J2AnFvdVonEOGOlX"],
    "max_per_referral": 10,
    "auto_use_own_referral": True,
    "api_key_name": "app",
    "api_key_expiry_days": 90,
    "poll_timeout_sec": 90,
    "poll_interval_sec": 4,
    "icloud_base_url": "https://icloud.22y.uk",
    "icloud_token": "",
    "global_proxy": "",
    "concurrency": 1,
}

_EMAIL_RE = re.compile(r"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}")
_STRICT_EMAIL_RE = re.compile(r"^[^@\s]+@[^@\s]+\.[^@\s]+$")
_URL_RE = re.compile(r"""https?://[^\s,|"'<>]+""")
_REF_RE = re.compile(r"[?&]ref=([A-Za-z0-9_\-]+)")
_OOB_RE = re.compile(r"oobCode=([A-Za-z0-9_\-%]+)")
_OWN_REF_RE = re.compile(r'referralCode\\?":\\?"([A-Za-z0-9_\-]+)\\?"')


def extract_ref_code(val: Any) -> str:
    """Extract a referral code from a raw code or signup?ref=... URL."""
    if val is None:
        return ""
    text = str(val).strip()
    if not text:
        return ""
    match = _REF_RE.search(text)
    if match:
        return match.group(1)
    return text


def generate_password() -> str:
    """Generate a 16-character strong random password."""
    upper = "ABCDEFGHJKLMNPQRSTUVWXYZ"
    lower = "abcdefghijkmnopqrstuvwxyz"
    digits = "23456789"
    symbols = "!@#%^*_+-="
    pool = upper + lower + digits + symbols

    chars = [
        secrets.choice(upper),
        secrets.choice(upper),
        secrets.choice(lower),
        secrets.choice(lower),
        secrets.choice(digits),
        secrets.choice(digits),
        secrets.choice(symbols),
        secrets.choice(symbols),
    ]
    for _ in range(8):
        chars.append(secrets.choice(pool))

    for i in range(len(chars) - 1, 0, -1):
        j = secrets.randbelow(i + 1)
        chars[i], chars[j] = chars[j], chars[i]
    return "".join(chars)


def parse_import_text(text: str) -> list[dict[str, str]]:
    """Parse JSON or delimited text into email/pickup_url pairs."""
    results: list[dict[str, str]] = []
    if not text or not text.strip():
        return results

    trimmed = text.strip()
    if trimmed.startswith("[") or trimmed.startswith("{"):
        try:
            obj = json.loads(trimmed)
            items = obj if isinstance(obj, list) else [obj]
            for it in items:
                if not isinstance(it, dict):
                    continue
                em = str(it.get("email") or "").strip()
                pu = str(
                    it.get("pickup_url") or it.get("pickup") or it.get("url") or ""
                ).strip()
                if _STRICT_EMAIL_RE.match(em) and re.match(r"^https?://", pu):
                    results.append({"email": em, "pickup_url": pu})
            if results:
                return results
        except Exception:
            pass

    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        em_match = _EMAIL_RE.search(line)
        url_match = _URL_RE.search(line)
        if em_match and url_match:
            results.append(
                {
                    "email": em_match.group(0).strip(),
                    "pickup_url": url_match.group(0).strip(),
                }
            )
    return results


def _read_json_file(path: Path, default: Any) -> Any:
    if not path.exists():
        return default
    raw = path.read_text(encoding="utf-8-sig")
    if not raw.strip():
        return default
    return json.loads(raw)


def _write_json_atomic(path: Path, data: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    payload = json.dumps(data, ensure_ascii=False, indent=2) + "\n"
    fd, tmp_name = tempfile.mkstemp(
        prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent)
    )
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(payload)
        os.replace(tmp_name, path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def _build_proxies(proxy: str) -> dict[str, str] | None:
    p = (proxy or "").strip()
    if not p:
        return None
    if p.lower().startswith("socks"):
        try:
            import socks  # noqa: F401
        except ImportError as exc:
            raise RuntimeError(
                "使用 SOCKS 代理需要 PySocks，请运行: pip install -r requirements.txt"
            ) from exc
    return {"http": p, "https": p}


def _http_request(
    session: requests.Session | None,
    method: str,
    url: str,
    *,
    headers: dict[str, str] | None = None,
    json_body: Any = None,
    data: Any = None,
    proxy: str = "",
    timeout_sec: int = 25,
) -> requests.Response:
    own_session = session is None
    sess = session or requests.Session()
    sess.trust_env = False
    try:
        proxies = _build_proxies(proxy)
        return sess.request(
            method=method.upper(),
            url=url,
            headers=headers,
            json=json_body,
            data=data,
            proxies=proxies,
            timeout=(15, timeout_sec),
            allow_redirects=True,
        )
    except requests.RequestException as exc:
        raise RuntimeError(f"HTTP 请求失败: {exc}") from exc
    finally:
        if own_session:
            sess.close()


def _now_iso() -> str:
    return datetime.now(timezone.utc).astimezone().isoformat()


def _extract_oob_codes(
    content: str, tried_codes: set[str]
) -> list[str]:
    candidates: list[str] = []
    seen = set(tried_codes)

    try:
        obj = json.loads(content)
        data = obj.get("data") if isinstance(obj, dict) else None
        msgs = data.get("messages") if isinstance(data, dict) else None
        if isinstance(msgs, list) and msgs:
            sorted_msgs = sorted(
                (m for m in msgs if isinstance(m, dict)),
                key=lambda m: str(m.get("date") or ""),
                reverse=True,
            )
            for msg in sorted_msgs:
                prev = str(msg.get("preview") or "").replace("\\u0026", "&")
                mm = _OOB_RE.search(prev)
                if mm:
                    code = urllib.parse.unquote(mm.group(1))
                    if code not in seen:
                        seen.add(code)
                        candidates.append(code)
    except Exception:
        pass

    if not candidates:
        decoded = content.replace("\\u0026", "&")
        for mm in _OOB_RE.finditer(decoded):
            code = urllib.parse.unquote(mm.group(1))
            if code not in seen:
                seen.add(code)
                candidates.append(code)

    return candidates


class AppState:
    """Thread-safe application state, persistence, and background worker."""

    def __init__(self, base_dir: Path, data_dir: Path) -> None:
        self.base_dir = base_dir
        self.data_dir = data_dir
        self.html_file = base_dir / "console.html"
        self.config_file = data_dir / "config.json"
        self.accounts_file = data_dir / "accounts.json"
        self.lock = threading.RLock()
        self._cond = threading.Condition(self.lock)

        self.running = False
        self.stop_requested = False
        self.current_id: str | None = None
        self.active_ids: list[str] = []
        self._inflight_ref_counts: dict[str, int] = {}
        self.logs: list[dict[str, str]] = []
        self._worker_thread: threading.Thread | None = None

        self.config: dict[str, Any] = dict(DEFAULT_CONFIG)
        self._init_storage()

    def _init_storage(self) -> None:
        with self.lock:
            self.data_dir.mkdir(parents=True, exist_ok=True)
            if not self.config_file.exists():
                _write_json_atomic(self.config_file, DEFAULT_CONFIG)
            loaded = _read_json_file(self.config_file, {})
            if isinstance(loaded, dict):
                self._apply_loaded_config(loaded)
            if not self.accounts_file.exists():
                _write_json_atomic(self.accounts_file, [])

    def _apply_loaded_config(self, loaded: dict[str, Any]) -> None:
        raw_refs = loaded.get("referral_codes")
        if isinstance(raw_refs, list):
            refs: list[str] = []
            for item in raw_refs:
                c = extract_ref_code(item)
                if c and c not in refs:
                    refs.append(c)
        else:
            refs = list(DEFAULT_CONFIG["referral_codes"])
        max_ref = loaded.get("max_per_referral")
        auto_own = loaded.get("auto_use_own_referral")
        key_name = loaded.get("api_key_name")
        key_days = loaded.get("api_key_expiry_days")
        poll_timeout = loaded.get("poll_timeout_sec")
        poll_interval = loaded.get("poll_interval_sec")
        ic_url = loaded.get("icloud_base_url")
        ic_token = loaded.get("icloud_token")
        proxy = loaded.get("global_proxy")
        raw_conc = loaded.get("concurrency")
        try:
            conc = max(1, min(20, int(raw_conc))) if raw_conc is not None else 1
        except (TypeError, ValueError):
            conc = 1

        self.config = {
            "referral_codes": refs,
            "max_per_referral": int(max_ref) if max_ref else 10,
            "auto_use_own_referral": (
                bool(auto_own) if auto_own is not None else True
            ),
            "api_key_name": str(key_name) if key_name else "app",
            "api_key_expiry_days": int(key_days) if key_days else 90,
            "poll_timeout_sec": int(poll_timeout) if poll_timeout else 90,
            "poll_interval_sec": int(poll_interval) if poll_interval else 4,
            "icloud_base_url": str(ic_url) if ic_url else "https://icloud.22y.uk",
            "icloud_token": str(ic_token) if ic_token else "",
            "global_proxy": str(proxy) if proxy else "",
            "concurrency": conc,
        }

    def save_config(self) -> None:
        with self.lock:
            _write_json_atomic(self.config_file, self.config)

    def add_log(self, message: str, level: str = "info") -> None:
        entry = {
            "time": datetime.now().strftime("%H:%M:%S"),
            "level": level,
            "message": message,
        }
        with self.lock:
            self.logs.append(entry)
            if len(self.logs) > 400:
                del self.logs[: len(self.logs) - 400]

    def clear_logs(self) -> None:
        with self.lock:
            self.logs.clear()

    def load_accounts(self) -> list[dict[str, Any]]:
        with self.lock:
            data = _read_json_file(self.accounts_file, [])
            if data is None:
                return []
            if isinstance(data, list):
                return [item for item in data if isinstance(item, dict)]
            if isinstance(data, dict):
                return [data]
            return []

    def save_accounts(self, accounts: list[dict[str, Any]]) -> None:
        with self.lock:
            _write_json_atomic(self.accounts_file, list(accounts))

    def update_account(self, acc_id: str, patch: dict[str, Any]) -> None:
        with self.lock:
            accounts = self.load_accounts()
            for item in accounts:
                if item.get("id") == acc_id:
                    item.update(patch)
                    break
            self.save_accounts(accounts)

    def get_referral_stats(
        self, accounts: list[dict[str, Any]] | None = None
    ) -> list[dict[str, Any]]:
        with self.lock:
            accs = accounts if accounts is not None else self.load_accounts()
            max_per = max(1, int(self.config.get("max_per_referral") or 10))
            configured_codes = list(self.config.get("referral_codes") or [])
            auto_own = bool(self.config.get("auto_use_own_referral", True))

        counts: dict[str, int] = {}
        for acc in accs:
            rc = str(acc.get("referral_code") or "").strip()
            if acc.get("status") == "done" and rc:
                counts[rc] = counts.get(rc, 0) + 1

        pool: list[dict[str, Any]] = []
        seen: set[str] = set()
        for raw_c in configured_codes:
            code = extract_ref_code(raw_c)
            if code and code not in seen:
                seen.add(code)
                used = counts.get(code, 0)
                inflight = self._inflight_ref_counts.get(code, 0)
                pool.append(
                    {
                        "code": code,
                        "source": "configured",
                        "used": used,
                        "inflight": inflight,
                        "max": max_per,
                        "remaining": max(0, max_per - used),
                    }
                )

        if auto_own:
            for acc in accs:
                own_code = str(acc.get("own_referral_code") or "").strip()
                if acc.get("status") == "done" and own_code and own_code not in seen:
                    seen.add(own_code)
                    used = counts.get(own_code, 0)
                    inflight = self._inflight_ref_counts.get(own_code, 0)
                    pool.append(
                        {
                            "code": own_code,
                            "source": f"auto:{acc.get('email', '')}",
                            "used": used,
                            "inflight": inflight,
                            "max": max_per,
                            "remaining": max(0, max_per - used),
                        }
                    )
        return pool

    def pick_referral_code(self) -> dict[str, Any] | None:
        pool = self.get_referral_stats()
        for entry in pool:
            if entry["used"] < entry["max"]:
                return {
                    "code": entry["code"],
                    "used": entry["used"],
                    "max": entry["max"],
                }
        return None

    def _reserve_referral_code_locked(self) -> dict[str, Any] | None:
        pool = self.get_referral_stats()
        for entry in pool:
            code = entry["code"]
            effective_used = entry["used"] + self._inflight_ref_counts.get(code, 0)
            if effective_used < entry["max"]:
                self._inflight_ref_counts[code] = (
                    self._inflight_ref_counts.get(code, 0) + 1
                )
                return {
                    "code": code,
                    "used": effective_used,
                    "max": entry["max"],
                }
        return None

    def clear_referrals(self, mode: str = "all", code: str = "") -> dict[str, Any]:
        with self.lock:
            current = list(self.config.get("referral_codes") or [])
            target = extract_ref_code(code)
            if target:
                kept = [c for c in current if extract_ref_code(c) != target]
                removed = len(current) - len(kept)
                if removed > 0:
                    self.add_log(f"已移除邀请码 {target}", "info")
            elif mode == "full":
                accounts = self.load_accounts()
                max_per = max(1, int(self.config.get("max_per_referral") or 10))
                counts: dict[str, int] = {}
                for acc in accounts:
                    rc = str(acc.get("referral_code") or "").strip()
                    if acc.get("status") == "done" and rc:
                        counts[rc] = counts.get(rc, 0) + 1
                kept = [
                    c for c in current if counts.get(extract_ref_code(c), 0) < max_per
                ]
                removed = len(current) - len(kept)
                if removed > 0:
                    self.add_log(f"已清理 {removed} 个已满额邀请码", "info")
                else:
                    self.add_log("没有需要清理的已满额邀请码", "info")
            else:
                kept = []
                removed = len(current)
                self.add_log(f"已清空所有已配置邀请码（共 {removed} 个）", "info")

            self.config["referral_codes"] = kept
            self.save_config()
            return {"ok": True, "removed": removed, "referral_codes": kept}

    def import_account_rows(
        self, rows: list[dict[str, str]], source_label: str = "导入"
    ) -> dict[str, Any]:
        with self.lock:
            existing = self.load_accounts()
            email_set = {
                str(e.get("email") or "").lower() for e in existing if e.get("email")
            }
            added = 0
            skipped = 0
            new_list = list(existing)
            for row in rows:
                email = row["email"]
                pickup_url = row["pickup_url"]
                key = email.lower()
                if key in email_set:
                    skipped += 1
                    continue
                email_set.add(key)
                new_list.append(
                    {
                        "id": uuid.uuid4().hex[:12],
                        "email": email,
                        "pickup_url": pickup_url,
                        "password": "",
                        "referral_code": "",
                        "own_referral_code": "",
                        "api_key": "",
                        "api_key_name": "",
                        "api_key_expires_at": "",
                        "firebase_uid": "",
                        "org_id": "",
                        "balance_micro_usd": None,
                        "balance_usd": None,
                        "balance_updated_at": "",
                        "status": "pending",
                        "message": "待注册",
                        "created_at": "",
                        "verified_at": "",
                    }
                )
                added += 1
            self.save_accounts(new_list)
        self.add_log(f"{source_label}完成：新增 {added} 条，重复跳过 {skipped} 条", "info")
        return {"ok": True, "added": added, "skipped": skipped}

    def get_state_payload(self) -> dict[str, Any]:
        with self.lock:
            accounts = self.load_accounts()
            ref_stats = self.get_referral_stats(accounts)
            return {
                "running": self.running,
                "stop_requested": self.stop_requested,
                "current_id": self.current_id,
                "accounts_file": str(self.accounts_file),
                "referral_codes": list(self.config["referral_codes"]),
                "max_per_referral": int(self.config["max_per_referral"]),
                "auto_use_own_referral": bool(self.config["auto_use_own_referral"]),
                "api_key_name": str(self.config["api_key_name"]),
                "poll_timeout_sec": int(self.config["poll_timeout_sec"]),
                "poll_interval_sec": int(self.config["poll_interval_sec"]),
                "icloud_base_url": str(self.config["icloud_base_url"]),
                "has_icloud_token": bool(str(self.config["icloud_token"]).strip()),
                "global_proxy": str(self.config["global_proxy"]),
                "concurrency": int(self.config.get("concurrency") or 1),
                "active_count": len(self.active_ids),
                "active_ids": list(self.active_ids),
                "referral_stats": ref_stats,
                "accounts": accounts,
                "logs": list(self.logs),
            }

    def start_worker(
        self,
        target_ids: list[str] | None = None,
        limit_count: int = 0,
        concurrency: int | None = None,
    ) -> bool:
        with self._cond:
            if self.running:
                return False
            self.running = True
            self.stop_requested = False
            self.active_ids = []
            self.current_id = None
            self._inflight_ref_counts = {}
            ids_copy = list(target_ids or [])
            if concurrency is not None and int(concurrency) > 0:
                eff_conc = max(1, min(20, int(concurrency)))
            else:
                eff_conc = max(1, min(20, int(self.config.get("concurrency") or 1)))
            thread = threading.Thread(
                target=self._run_worker,
                args=(ids_copy, int(limit_count or 0), eff_conc),
                daemon=True,
            )
            self._worker_thread = thread
            thread.start()
            return True

    def _sleep_interruptible(self, seconds: float) -> None:
        end_at = time.monotonic() + max(0.0, seconds)
        while time.monotonic() < end_at:
            if self.stop_requested:
                break
            time.sleep(min(0.25, max(0.0, end_at - time.monotonic())))

    def _register_single_account(
        self,
        acc: dict[str, Any],
        picked_ref: dict[str, Any],
        worker_cfg: dict[str, Any],
    ) -> None:
        poll_timeout = int(worker_cfg["poll_timeout"])
        poll_interval = int(worker_cfg["poll_interval"])
        key_name = str(worker_cfg["key_name"])
        key_days = int(worker_cfg["key_days"])
        proxy = str(worker_cfg["proxy"])

        ref_code = str(picked_ref["code"])
        acc_id = str(acc["id"])
        email = str(acc["email"])
        pickup_url = str(acc["pickup_url"])
        password = str(acc.get("password") or "") or generate_password()

        session = requests.Session()
        session.trust_env = False
        final_patch: dict[str, Any] = {
            "status": "failed",
            "message": "未知错误",
        }
        try:
            self.update_account(
                acc_id,
                {
                    "status": "registering",
                    "password": password,
                    "referral_code": ref_code,
                    "message": (
                        f"使用邀请码 {ref_code} "
                        f"({picked_ref['used'] + 1}/{picked_ref['max']}) 注册中..."
                    ),
                },
            )
            self.add_log(
                f"[{email}] Step 1: 绑定邀请码 {ref_code} "
                f"(当前配额 {picked_ref['used']}/{picked_ref['max']})",
                "info",
            )

            ref_headers = {
                "Content-Type": "application/json",
                "Origin": "https://platform.asari.ai",
                "Referer": f"https://platform.asari.ai/signup?ref={ref_code}",
                "User-Agent": USER_AGENT,
            }
            ref_resp = _http_request(
                session,
                "POST",
                "https://platform.asari.ai/api/auth/referral",
                headers=ref_headers,
                json_body={"code": ref_code},
                proxy=proxy,
            )
            if not (200 <= ref_resp.status_code < 300):
                raise RuntimeError(
                    f"绑定邀请码失败 (HTTP {ref_resp.status_code}): {ref_resp.text}"
                )
            self.add_log(
                f"[{email}] 邀请码绑定完成 (HTTP {ref_resp.status_code})",
                "info",
            )

            fb_headers = {
                "Content-Type": "application/json",
                "Origin": "https://platform.asari.ai",
                "Referer": "https://platform.asari.ai/",
            }

            # Step 2: Firebase SignUp (fallback to SignIn on EMAIL_EXISTS)
            self.add_log(f"[{email}] Step 2: Firebase 创建账号...", "info")
            signup_payload = {
                "email": email,
                "password": password,
                "returnSecureToken": True,
            }
            signup_raw = _http_request(
                None,
                "POST",
                f"https://identitytoolkit.googleapis.com/v1/accounts:signUp?key={FIREBASE_API_KEY}",
                headers=fb_headers,
                json_body=signup_payload,
                proxy=proxy,
            )
            if not (200 <= signup_raw.status_code < 300):
                if "EMAIL_EXISTS" in signup_raw.text:
                    self.add_log(
                        f"[{email}] 邮箱已在 Firebase 存在，尝试直接登录继续验证...",
                        "warn",
                    )
                    signup_raw = _http_request(
                        None,
                        "POST",
                        f"https://identitytoolkit.googleapis.com/v1/accounts:signInWithPassword?key={FIREBASE_API_KEY}",
                        headers=fb_headers,
                        json_body=signup_payload,
                        proxy=proxy,
                    )
                    if not (200 <= signup_raw.status_code < 300):
                        raise RuntimeError(
                            f"Firebase 登录失败 (HTTP {signup_raw.status_code}): {signup_raw.text}"
                        )
                else:
                    raise RuntimeError(
                        f"Firebase 注册失败 (HTTP {signup_raw.status_code}): {signup_raw.text}"
                    )

            signup_resp = signup_raw.json()
            uid = str(signup_resp["localId"])
            id_token = str(signup_resp["idToken"])
            refresh_token = str(signup_resp["refreshToken"])

            self.update_account(
                acc_id,
                {
                    "firebase_uid": uid,
                    "created_at": _now_iso(),
                    "message": "已创建 Firebase 账号，发送验证邮件...",
                },
            )
            self.add_log(
                f"[{email}] Firebase 账号创建成功 (UID={uid})", "success"
            )

            # Step 3: Send verification email
            self.add_log(f"[{email}] Step 3: 发送邮箱验证邮件...", "info")
            oob_raw = _http_request(
                None,
                "POST",
                f"https://identitytoolkit.googleapis.com/v1/accounts:sendOobCode?key={FIREBASE_API_KEY}",
                headers=fb_headers,
                json_body={"requestType": "VERIFY_EMAIL", "idToken": id_token},
                proxy=proxy,
            )
            if not (200 <= oob_raw.status_code < 300):
                raise RuntimeError(
                    f"发送验证邮件失败 (HTTP {oob_raw.status_code}): {oob_raw.text}"
                )

            self.update_account(
                acc_id,
                {"status": "verifying", "message": "等待验证邮件到达..."},
            )

            # Step 4: Poll pickup URL directly (no proxy) with ?body=1
            sep = "&" if "?" in pickup_url else "?"
            poll_url = f"{pickup_url}{sep}body=1"
            tried_codes: set[str] = set()
            verified_ok = False
            deadline = time.monotonic() + poll_timeout
            attempt = 0

            while time.monotonic() < deadline:
                if self.stop_requested:
                    break
                attempt += 1
                candidate_codes: list[str] = []
                try:
                    mail_resp = _http_request(
                        None,
                        "GET",
                        poll_url,
                        proxy="",
                        timeout_sec=20,
                    )
                    candidate_codes = _extract_oob_codes(
                        mail_resp.text, tried_codes
                    )
                except Exception as exc:
                    self.add_log(
                        f"[{email}] 第 {attempt} 次取件异常: {exc}", "warn"
                    )

                for oob_code in candidate_codes:
                    tried_codes.add(oob_code)
                    self.add_log(
                        f"[{email}] 第 {attempt} 次取件提取到 oobCode，正在核销...",
                        "info",
                    )
                    verify_raw = _http_request(
                        None,
                        "POST",
                        f"https://identitytoolkit.googleapis.com/v1/accounts:update?key={FIREBASE_API_KEY}",
                        headers=fb_headers,
                        json_body={"oobCode": oob_code},
                        proxy=proxy,
                    )
                    if 200 <= verify_raw.status_code < 300:
                        verify_resp = verify_raw.json()
                        if verify_resp.get("emailVerified"):
                            self.add_log(
                                f"[{email}] 邮箱验证成功！", "success"
                            )
                            verified_ok = True
                            break
                    elif (
                        "INVALID_OOB_CODE" in verify_raw.text
                        or "EXPIRED_OOB_CODE" in verify_raw.text
                    ):
                        self.add_log(
                            f"[{email}] 跳过已失效旧验证码，继续等待最新邮件...",
                            "warn",
                        )
                    else:
                        raise RuntimeError(
                            f"核销验证链接失败 (HTTP {verify_raw.status_code}): {verify_raw.text}"
                        )

                if verified_ok:
                    break
                self._sleep_interruptible(poll_interval)

            if not verified_ok:
                raise RuntimeError(
                    f"取件超时（{poll_timeout}秒内未收到有效的验证邮件）"
                )

            # Step 5: Refresh ID token
            self.add_log(
                f"[{email}] Step 5: 刷新 Firebase ID Token...", "info"
            )
            token_raw = _http_request(
                None,
                "POST",
                f"https://securetoken.googleapis.com/v1/token?key={FIREBASE_API_KEY}",
                headers={"Content-Type": "application/x-www-form-urlencoded"},
                data={
                    "grant_type": "refresh_token",
                    "refresh_token": refresh_token,
                },
                proxy=proxy,
            )
            if not (200 <= token_raw.status_code < 300):
                raise RuntimeError(
                    f"刷新 Token 失败 (HTTP {token_raw.status_code}): {token_raw.text}"
                )
            new_id_token = str(token_raw.json()["id_token"])

            # Step 6: Establish platform session with referral cookie
            self.add_log(
                f"[{email}] Step 6: 建立 Asari 平台会话（携带邀请码 Cookie）...",
                "info",
            )
            sess_resp = _http_request(
                session,
                "POST",
                "https://platform.asari.ai/api/auth/session",
                headers=ref_headers,
                json_body={"idToken": new_id_token},
                proxy=proxy,
            )
            if not (200 <= sess_resp.status_code < 300):
                raise RuntimeError(
                    f"建立平台会话失败 (HTTP {sess_resp.status_code}): {sess_resp.text}"
                )

            # Step 7: Fetch own referral code from dashboard /
            self.add_log(
                f"[{email}] Step 7: 获取本账号专属邀请码...", "info"
            )
            own_ref = ""
            try:
                home_resp = _http_request(
                    session,
                    "GET",
                    "https://platform.asari.ai/",
                    headers={"User-Agent": USER_AGENT},
                    proxy=proxy,
                )
                rm = _OWN_REF_RE.search(home_resp.text)
                if rm:
                    own_ref = rm.group(1)
                    self.add_log(
                        f"[{email}] 获取到本账号邀请码: {own_ref}", "success"
                    )
                else:
                    self.add_log(
                        f"[{email}] 未在首页提取到本账号邀请码", "warn"
                    )
            except Exception as exc:
                self.add_log(
                    f"[{email}] 获取本账号邀请码失败: {exc}", "warn"
                )

            # Step 8: Create API Key
            self.add_log(
                f"[{email}] Step 8: 创建 API Key (名称: {key_name})...", "info"
            )
            created_key = ""
            created_expires = ""
            org_id = ""
            try:
                keys_info_raw = _http_request(
                    session,
                    "GET",
                    "https://platform.asari.ai/api/api-keys",
                    headers={"User-Agent": USER_AGENT},
                    proxy=proxy,
                )
                keys_info = keys_info_raw.json()
                org_id = str(keys_info.get("current_org_id") or "")
                key_headers = {
                    "Content-Type": "application/json",
                    "Origin": "https://platform.asari.ai",
                    "Referer": "https://platform.asari.ai/api-keys",
                    "User-Agent": USER_AGENT,
                }
                create_body = {
                    "key_name": key_name,
                    "expires_in_days": key_days,
                    "roles": ["inference_only"],
                    "org_id": org_id,
                }
                key_raw = _http_request(
                    session,
                    "POST",
                    "https://platform.asari.ai/api/api-keys",
                    headers=key_headers,
                    json_body=create_body,
                    proxy=proxy,
                )
                if 200 <= key_raw.status_code < 300:
                    key_resp = key_raw.json()
                    created_key = str(key_resp.get("api_key") or "")
                    created_expires = str(key_resp.get("expires_at") or "")
                    self.add_log(
                        f"[{email}] API Key ({key_name}) 创建成功!", "success"
                    )
                else:
                    self.add_log(
                        f"[{email}] 创建 API Key 返回 HTTP {key_raw.status_code}: {key_raw.text}",
                        "warn",
                    )
            except Exception as exc:
                self.add_log(
                    f"[{email}] 创建 API Key 失败: {exc}", "warn"
                )

            # Step 9: Query account balance
            bal_micro: int | None = None
            bal_usd: float | None = None
            bal_time = ""
            if org_id:
                try:
                    encoded_org = urllib.parse.quote(org_id, safe="")
                    bal_raw = _http_request(
                        session,
                        "GET",
                        f"https://platform.asari.ai/api/billing/balance?org_id={encoded_org}",
                        headers={"User-Agent": USER_AGENT},
                        proxy=proxy,
                    )
                    if 200 <= bal_raw.status_code < 300:
                        bal_obj = bal_raw.json()
                        bal_micro = int(bal_obj["balance_micro_usd"])
                        bal_usd = round(bal_micro / 1_000_000.0, 4)
                        bal_time = _now_iso()
                        self.add_log(
                            f"[{email}] 账号余额: ${bal_usd:.2f}", "info"
                        )
                except Exception as exc:
                    self.add_log(
                        f"[{email}] 查询余额失败: {exc}", "warn"
                    )

            final_patch = {
                "status": "done",
                "own_referral_code": own_ref,
                "api_key": created_key,
                "api_key_name": key_name,
                "api_key_expires_at": created_expires,
                "org_id": org_id,
                "balance_micro_usd": bal_micro,
                "balance_usd": bal_usd,
                "balance_updated_at": bal_time,
                "message": f"注册完成 | 自身邀请码: {own_ref}",
                "verified_at": _now_iso(),
            }
            self.add_log(
                f"[{email}] 全流程完成！(UID={uid}, 自身邀请码={own_ref})",
                "success",
            )
        except Exception as exc:
            err_msg = str(exc)
            final_patch = {"status": "failed", "message": err_msg}
            self.add_log(f"[{email}] 失败: {err_msg}", "error")
        finally:
            session.close()
            with self._cond:
                self.update_account(acc_id, final_patch)
                rem = self._inflight_ref_counts.get(ref_code, 0) - 1
                if rem > 0:
                    self._inflight_ref_counts[ref_code] = rem
                else:
                    self._inflight_ref_counts.pop(ref_code, None)
                if acc_id in self.active_ids:
                    self.active_ids.remove(acc_id)
                self.current_id = self.active_ids[0] if self.active_ids else None
                self._cond.notify_all()

    def _run_worker(
        self, target_ids: list[str], limit_count: int, concurrency: int = 1
    ) -> None:
        try:
            with self.lock:
                poll_timeout = int(self.config.get("poll_timeout_sec") or 90)
                poll_interval = int(self.config.get("poll_interval_sec") or 4)
                key_name = str(self.config.get("api_key_name") or "app")
                key_days = int(self.config.get("api_key_expiry_days") or 90)
                proxy = str(self.config.get("global_proxy") or "")
                max_per_ref = int(self.config.get("max_per_referral") or 10)

            if poll_timeout < 15:
                poll_timeout = 90
            if poll_interval < 2:
                poll_interval = 4

            all_accounts = self.load_accounts()
            if target_ids:
                target_set = set(target_ids)
                queue = [
                    a
                    for a in all_accounts
                    if a.get("id") in target_set and a.get("status") != "done"
                ]
            else:
                queue = [
                    a
                    for a in all_accounts
                    if a.get("status") in ("pending", "failed")
                ]
                if limit_count > 0:
                    queue = queue[:limit_count]

            if not queue:
                self.add_log("没有待处理的账号。", "warn")
                return

            worker_count = max(1, min(20, int(concurrency or 1)))
            actual_workers = min(worker_count, len(queue))
            proxy_label = proxy.strip() if proxy.strip() else "直连（未设置代理）"
            limit_label = f"（数量限制: {limit_count}）" if limit_count > 0 else ""
            self.add_log(
                f"开始批量注册任务，本次计划 {len(queue)} 个账号{limit_label} | "
                f"并发: {actual_workers} | 代理: {proxy_label} | Key名称: {key_name}",
                "info",
            )

            worker_cfg = {
                "poll_timeout": poll_timeout,
                "poll_interval": poll_interval,
                "key_name": key_name,
                "key_days": key_days,
                "proxy": proxy,
            }
            pending = deque(queue)
            quota_exhausted = False
            stop_logged = False
            cooldown_sec = 2.0 if actual_workers == 1 else 0.5

            def worker_loop() -> None:
                nonlocal quota_exhausted, stop_logged
                while True:
                    acc: dict[str, Any] | None = None
                    picked_ref: dict[str, Any] | None = None
                    has_more = False

                    with self._cond:
                        while True:
                            if self.stop_requested:
                                if not stop_logged:
                                    stop_logged = True
                                    self.add_log(
                                        "收到停止指令，已终止后续任务。", "warn"
                                    )
                                return
                            if quota_exhausted or not pending:
                                return

                            picked_ref = self._reserve_referral_code_locked()
                            if picked_ref is not None:
                                acc = pending.popleft()
                                acc_id = str(acc["id"])
                                self.active_ids.append(acc_id)
                                self.current_id = self.active_ids[0]
                                has_more = bool(pending)
                                break

                            if self.active_ids:
                                self._cond.wait(timeout=0.5)
                                continue

                            quota_exhausted = True
                            if not self.get_referral_stats():
                                self.add_log(
                                    "当前邀请码池为空，已停止注册，请先配置邀请码。",
                                    "error",
                                )
                            else:
                                self.add_log(
                                    f"所有可用邀请码均已达到上限（每个最多 {max_per_ref} 个），已自动停止，请补充新邀请码。",
                                    "error",
                                )
                            self._cond.notify_all()
                            return

                    assert acc is not None and picked_ref is not None
                    self._register_single_account(acc, picked_ref, worker_cfg)
                    if has_more and not self.stop_requested:
                        self._sleep_interruptible(cooldown_sec)

            threads = [
                threading.Thread(target=worker_loop, daemon=True)
                for _ in range(actual_workers)
            ]
            for t in threads:
                t.start()
            for t in threads:
                t.join()
        finally:
            with self._cond:
                self.running = False
                self.current_id = None
                self.active_ids = []
                self._inflight_ref_counts = {}
                self.stop_requested = False
                self._cond.notify_all()


class ConsoleHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, server_address: tuple[str, int], state: AppState) -> None:
        self.state = state
        super().__init__(server_address, ConsoleRequestHandler)


class ConsoleRequestHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
        return

    @property
    def app(self) -> AppState:
        return self.server.state  # type: ignore[attr-defined]

    def _send_bytes(
        self,
        status: int,
        content_type: str,
        payload: bytes,
        extra_headers: dict[str, str] | None = None,
    ) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("Cache-Control", "no-store")
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()
        self.wfile.write(payload)

    def _send_json(self, status: int, obj: Any) -> None:
        data = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self._send_bytes(status, "application/json; charset=utf-8", data)

    def _read_json_body(self) -> dict[str, Any]:
        length = int(self.headers.get("Content-Length") or 0)
        if length <= 0:
            return {}
        raw = self.rfile.read(length).decode("utf-8", errors="replace")
        if not raw.strip():
            return {}
        parsed = json.loads(raw)
        return parsed if isinstance(parsed, dict) else {}

    def do_GET(self) -> None:
        parsed_url = urllib.parse.urlsplit(self.path)
        path = parsed_url.path
        try:
            if path in ("/", "/index.html"):
                html = self.app.html_file.read_text(encoding="utf-8")
                self._send_bytes(200, "text/html; charset=utf-8", html.encode("utf-8"))
            elif path == "/api/state":
                self._send_json(200, self.app.get_state_payload())
            elif path == "/api/export":
                qs = urllib.parse.parse_qs(parsed_url.query)
                fmt = (qs.get("format") or ["json"])[0].lower()
                accounts = self.app.load_accounts()
                if fmt == "csv":
                    buf = io.StringIO()
                    writer = csv.writer(
                        buf, quoting=csv.QUOTE_ALL, lineterminator="\r\n"
                    )
                    writer.writerow(
                        [
                            "email",
                            "password",
                            "used_referral_code",
                            "own_referral_code",
                            "api_key",
                            "balance_usd",
                            "firebase_uid",
                            "status",
                            "pickup_url",
                            "verified_at",
                        ]
                    )
                    for a in accounts:
                        bal = a.get("balance_usd")
                        b_str = "" if bal is None else str(bal)
                        writer.writerow(
                            [
                                a.get("email") or "",
                                a.get("password") or "",
                                a.get("referral_code") or "",
                                a.get("own_referral_code") or "",
                                a.get("api_key") or "",
                                b_str,
                                a.get("firebase_uid") or "",
                                a.get("status") or "",
                                a.get("pickup_url") or "",
                                a.get("verified_at") or "",
                            ]
                        )
                    self._send_bytes(
                        200,
                        "text/csv; charset=utf-8",
                        buf.getvalue().encode("utf-8"),
                        {"Content-Disposition": "attachment; filename=asari_accounts.csv"},
                    )
                elif fmt == "txt":
                    lines = []
                    for a in accounts:
                        bal = a.get("balance_usd")
                        b_str = f"${float(bal):.2f}" if bal is not None else "-"
                        lines.append(
                            f"{a.get('email') or ''}----"
                            f"{a.get('password') or ''}----"
                            f"{a.get('own_referral_code') or ''}----"
                            f"{a.get('api_key') or ''}----"
                            f"{b_str}----"
                            f"{a.get('status') or ''}"
                        )
                    self._send_bytes(
                        200,
                        "text/plain; charset=utf-8",
                        "\r\n".join(lines).encode("utf-8"),
                        {"Content-Disposition": "attachment; filename=asari_accounts.txt"},
                    )
                else:
                    body = json.dumps(accounts, ensure_ascii=False, indent=2)
                    self._send_bytes(
                        200,
                        "application/json; charset=utf-8",
                        body.encode("utf-8"),
                        {"Content-Disposition": "attachment; filename=asari_accounts.json"},
                    )
            else:
                self._send_json(404, {"error": "Not found"})
        except Exception as exc:
            self._send_json(500, {"error": str(exc)})

    def do_POST(self) -> None:
        path = urllib.parse.urlsplit(self.path).path
        try:
            if path == "/api/import":
                body = self._read_json_body()
                parsed = parse_import_text(str(body.get("text") or ""))
                res = self.app.import_account_rows(parsed, "手动导入")
                self._send_json(200, res)

            elif path == "/api/proxy/test":
                body = self._read_json_body()
                if "global_proxy" in body and body["global_proxy"] is not None:
                    test_proxy = str(body["global_proxy"]).strip()
                else:
                    test_proxy = str(self.app.config.get("global_proxy") or "")
                t0 = time.monotonic()
                try:
                    resp = _http_request(
                        None,
                        "GET",
                        "https://api.ipify.org?format=json",
                        proxy=test_proxy,
                        timeout_sec=15,
                    )
                    ms = int((time.monotonic() - t0) * 1000)
                    if 200 <= resp.status_code < 300:
                        ip = str(resp.json().get("ip") or "")
                        label = test_proxy if test_proxy else "直连"
                        self.app.add_log(
                            f"代理测试成功 ({label}) -> 出口 IP: {ip} ({ms}ms)",
                            "success",
                        )
                        self._send_json(200, {"ok": True, "ip": ip, "ms": ms})
                    else:
                        raise RuntimeError(f"HTTP {resp.status_code}: {resp.text}")
                except Exception as exc:
                    err_msg = str(exc)
                    self.app.add_log(f"代理测试失败: {err_msg}", "error")
                    self._send_json(502, {"ok": False, "error": err_msg})

            elif path == "/api/sync-icloud":
                body = self._read_json_body()
                with self.app.lock:
                    if body.get("base_url"):
                        self.app.config["icloud_base_url"] = (
                            str(body["base_url"]).strip().rstrip("/")
                        )
                    if body.get("token") is not None and str(body.get("token")).strip():
                        self.app.config["icloud_token"] = str(body["token"]).strip()
                    self.app.save_config()
                    base_url = str(self.app.config["icloud_base_url"]).rstrip("/")
                    ic_token = str(self.app.config["icloud_token"])
                    proxy = str(self.app.config["global_proxy"])

                headers: dict[str, str] = {"Accept": "application/json"}
                if ic_token.strip():
                    headers["Authorization"] = f"Bearer {ic_token}"

                self.app.add_log(
                    f"正在连接 {base_url} 同步 iCloud 别名邮箱...", "info"
                )
                ic_raw = _http_request(
                    None,
                    "GET",
                    f"{base_url}/api/accounts",
                    headers=headers,
                    proxy=proxy,
                    timeout_sec=20,
                )
                if ic_raw.status_code == 401:
                    err_msg = (
                        "icloud.22y.uk 返回 401 未经授权，请填写正确的 API Token"
                        "（可在 icloud.22y.uk 页面设置或 F12 -> "
                        "localStorage['icloud-prime.api-token'] 中获取）。"
                    )
                    self.app.add_log(err_msg, "error")
                    self._send_json(401, {"ok": False, "error": err_msg})
                    return
                if not (200 <= ic_raw.status_code < 300):
                    raise RuntimeError(
                        f"获取账号列表失败 (HTTP {ic_raw.status_code}): {ic_raw.text}"
                    )

                ic_accounts = ic_raw.json()
                acc_payload = (
                    ic_accounts.get("data")
                    if isinstance(ic_accounts, dict)
                    and ic_accounts.get("data") is not None
                    else ic_accounts
                )
                if isinstance(acc_payload, list):
                    acc_arr = acc_payload
                elif acc_payload is not None:
                    acc_arr = [acc_payload]
                else:
                    acc_arr = []

                rows: list[dict[str, str]] = []
                total_aliases = 0
                for ia in acc_arr:
                    if not isinstance(ia, dict) or not ia.get("id"):
                        continue
                    acc_id_enc = urllib.parse.quote(str(ia["id"]), safe="")
                    alias_url = f"{base_url}/api/aliases?account_id={acc_id_enc}"
                    alias_raw = _http_request(
                        None,
                        "GET",
                        alias_url,
                        headers=headers,
                        proxy=proxy,
                        timeout_sec=60,
                    )
                    if not (200 <= alias_raw.status_code < 300):
                        self.app.add_log(
                            f"拉取账号 {ia['id']} 别名失败 (HTTP {alias_raw.status_code})",
                            "warn",
                        )
                        continue

                    alias_resp = alias_raw.json()
                    alias_container = (
                        alias_resp.get("data")
                        if isinstance(alias_resp, dict)
                        and alias_resp.get("data") is not None
                        else alias_resp
                    )
                    if isinstance(alias_container, dict) and alias_container.get("aliases") is not None:
                        aliases = alias_container.get("aliases") or []
                    elif isinstance(alias_container, list):
                        aliases = alias_container
                    else:
                        aliases = []

                    for al in aliases:
                        if not isinstance(al, dict):
                            continue
                        total_aliases += 1
                        if al.get("isActive") is False or al.get("active") is False:
                            continue
                        em = str(al.get("email") or "").strip()
                        pu = str(al.get("pickup_url") or "").strip()
                        if pu.startswith("/"):
                            pu = f"{base_url}{pu}"
                        if _STRICT_EMAIL_RE.match(em) and re.match(r"^https?://", pu):
                            rows.append({"email": em, "pickup_url": pu})

                imp_res = self.app.import_account_rows(rows, "icloud.22y.uk 同步")
                imp_res["icloud_accounts"] = len(acc_arr)
                imp_res["total_aliases"] = total_aliases
                self._send_json(200, imp_res)

            elif path == "/api/balance/refresh":
                body = self._read_json_body()
                target_id = str(body.get("id") or "")
                proxy = str(self.app.config.get("global_proxy") or "")
                all_accounts = self.app.load_accounts()
                if target_id:
                    targets = [
                        a
                        for a in all_accounts
                        if a.get("id") == target_id and a.get("status") == "done"
                    ]
                else:
                    targets = [
                        a
                        for a in all_accounts
                        if a.get("status") == "done"
                        and str(a.get("password") or "").strip()
                    ]

                updated_count = 0
                failed_count = 0
                for acc in targets:
                    session = requests.Session()
                    session.trust_env = False
                    try:
                        fb_headers = {
                            "Content-Type": "application/json",
                            "Origin": "https://platform.asari.ai",
                            "Referer": "https://platform.asari.ai/",
                        }
                        s_raw = _http_request(
                            None,
                            "POST",
                            f"https://identitytoolkit.googleapis.com/v1/accounts:signInWithPassword?key={FIREBASE_API_KEY}",
                            headers=fb_headers,
                            json_body={
                                "email": acc["email"],
                                "password": acc["password"],
                                "returnSecureToken": True,
                            },
                            proxy=proxy,
                            timeout_sec=20,
                        )
                        if not (200 <= s_raw.status_code < 300):
                            raise RuntimeError(f"Firebase 登录失败 HTTP {s_raw.status_code}")
                        id_token = str(s_raw.json()["idToken"])

                        hdrs = {
                            "Content-Type": "application/json",
                            "Origin": "https://platform.asari.ai",
                            "Referer": "https://platform.asari.ai/login",
                            "User-Agent": USER_AGENT,
                        }
                        sess_raw = _http_request(
                            session,
                            "POST",
                            "https://platform.asari.ai/api/auth/session",
                            headers=hdrs,
                            json_body={"idToken": id_token},
                            proxy=proxy,
                            timeout_sec=20,
                        )
                        if not (200 <= sess_raw.status_code < 300):
                            raise RuntimeError(
                                f"会话建立失败 HTTP {sess_raw.status_code}"
                            )

                        org_id = str(acc.get("org_id") or "")
                        if not org_id.strip():
                            k_raw = _http_request(
                                session,
                                "GET",
                                "https://platform.asari.ai/api/api-keys",
                                headers={"User-Agent": USER_AGENT},
                                proxy=proxy,
                                timeout_sec=20,
                            )
                            if 200 <= k_raw.status_code < 300:
                                org_id = str(k_raw.json().get("current_org_id") or "")
                        if not org_id.strip():
                            raise RuntimeError("未获取到 org_id")

                        encoded_org = urllib.parse.quote(org_id, safe="")
                        b_raw = _http_request(
                            session,
                            "GET",
                            f"https://platform.asari.ai/api/billing/balance?org_id={encoded_org}",
                            headers={"User-Agent": USER_AGENT},
                            proxy=proxy,
                            timeout_sec=20,
                        )
                        if not (200 <= b_raw.status_code < 300):
                            raise RuntimeError(f"查询余额失败 HTTP {b_raw.status_code}")

                        bal_obj = b_raw.json()
                        bal_micro = int(bal_obj["balance_micro_usd"])
                        bal_usd = round(bal_micro / 1_000_000.0, 4)
                        self.app.update_account(
                            str(acc["id"]),
                            {
                                "org_id": org_id,
                                "balance_micro_usd": bal_micro,
                                "balance_usd": bal_usd,
                                "balance_updated_at": _now_iso(),
                            },
                        )
                        updated_count += 1
                    except Exception as exc:
                        failed_count += 1
                        self.app.add_log(
                            f"[{acc.get('email', '')}] 刷新余额失败: {exc}", "warn"
                        )
                    finally:
                        session.close()

                self.app.add_log(
                    f"余额刷新完成：成功 {updated_count} 个，失败 {failed_count} 个",
                    "info",
                )
                self._send_json(
                    200,
                    {"ok": True, "updated": updated_count, "failed": failed_count},
                )

            elif path == "/api/config":
                body = self._read_json_body()
                with self.app.lock:
                    if body.get("referral_codes") is not None:
                        raw_val = body["referral_codes"]
                        if isinstance(raw_val, str):
                            raw_list = re.split(r"[\r\n,;]+", raw_val)
                        elif isinstance(raw_val, list):
                            raw_list = [str(x) for x in raw_val]
                        else:
                            raw_list = []
                        clean_codes: list[str] = []
                        for item in raw_list:
                            c = extract_ref_code(item)
                            if c and c not in clean_codes:
                                clean_codes.append(c)
                        self.app.config["referral_codes"] = clean_codes

                    if body.get("max_per_referral"):
                        val = int(body["max_per_referral"])
                        self.app.config["max_per_referral"] = max(1, min(10, val))

                    if "auto_use_own_referral" in body and body["auto_use_own_referral"] is not None:
                        self.app.config["auto_use_own_referral"] = bool(
                            body["auto_use_own_referral"]
                        )

                    if body.get("api_key_name"):
                        self.app.config["api_key_name"] = str(
                            body["api_key_name"]
                        ).strip()

                    if body.get("poll_timeout_sec"):
                        self.app.config["poll_timeout_sec"] = max(
                            15, int(body["poll_timeout_sec"])
                        )

                    if body.get("icloud_base_url"):
                        self.app.config["icloud_base_url"] = (
                            str(body["icloud_base_url"]).strip().rstrip("/")
                        )

                    if (
                        body.get("icloud_token") is not None
                        and str(body.get("icloud_token")).strip()
                    ):
                        self.app.config["icloud_token"] = str(
                            body["icloud_token"]
                        ).strip()

                    if "global_proxy" in body and body["global_proxy"] is not None:
                        self.app.config["global_proxy"] = str(
                            body["global_proxy"]
                        ).strip()

                    if "concurrency" in body and body["concurrency"] is not None:
                        try:
                            conc_val = int(body["concurrency"])
                        except (TypeError, ValueError):
                            conc_val = 1
                        self.app.config["concurrency"] = max(1, min(20, conc_val))

                    self.app.save_config()
                    cfg_copy = dict(self.app.config)

                p_msg = (
                    cfg_copy["global_proxy"] if cfg_copy["global_proxy"] else "直连"
                )
                self.app.add_log(
                    f"配置已保存：每码上限={cfg_copy['max_per_referral']}，"
                    f"Key={cfg_copy['api_key_name']}，并发={cfg_copy['concurrency']}，代理={p_msg}",
                    "info",
                )
                self._send_json(
                    200,
                    {
                        "ok": True,
                        "referral_codes": cfg_copy["referral_codes"],
                        "max_per_referral": cfg_copy["max_per_referral"],
                        "auto_use_own_referral": cfg_copy["auto_use_own_referral"],
                        "api_key_name": cfg_copy["api_key_name"],
                        "poll_timeout_sec": cfg_copy["poll_timeout_sec"],
                        "global_proxy": cfg_copy["global_proxy"],
                        "concurrency": cfg_copy["concurrency"],
                    },
                )

            elif path == "/api/start":
                body = self._read_json_body()
                raw_ids = body.get("ids")
                target_ids = (
                    [str(x) for x in raw_ids] if isinstance(raw_ids, list) else []
                )
                raw_limit = body.get("limit")
                limit_count = int(raw_limit) if raw_limit and int(raw_limit) > 0 else 0
                raw_conc = body.get("concurrency")
                req_conc: int | None = None
                if raw_conc is not None:
                    try:
                        parsed_conc = int(raw_conc)
                        if parsed_conc > 0:
                            req_conc = max(1, min(20, parsed_conc))
                    except (TypeError, ValueError):
                        pass
                started = self.app.start_worker(
                    target_ids, limit_count, concurrency=req_conc
                )
                eff_conc = (
                    req_conc
                    if req_conc is not None
                    else int(self.app.config.get("concurrency") or 1)
                )
                self._send_json(
                    200,
                    {
                        "ok": started,
                        "running": self.app.running,
                        "limit": limit_count,
                        "concurrency": eff_conc,
                    },
                )

            elif path == "/api/stop":
                with self.app._cond:
                    self.app.stop_requested = True
                    self.app._cond.notify_all()
                self.app.add_log("已请求停止，等待当前步骤结束...", "warn")
                self._send_json(200, {"ok": True})

            elif path == "/api/delete":
                body = self._read_json_body()
                with self.app.lock:
                    existing = self.app.load_accounts()
                    if body.get("id"):
                        del_id = str(body["id"])
                        kept = [a for a in existing if a.get("id") != del_id]
                        self.app.save_accounts(kept)
                        self.app.add_log(f"已删除账号记录 {del_id}", "info")
                    elif body.get("mode") == "failed":
                        kept = [a for a in existing if a.get("status") != "failed"]
                        self.app.save_accounts(kept)
                        self.app.add_log("已清理所有失败记录", "info")
                self._send_json(200, {"ok": True})

            elif path == "/api/logs/clear":
                self.app.clear_logs()
                self._send_json(200, {"ok": True})

            elif path == "/api/referrals/clear":
                if self.app.running:
                    self._send_json(
                        409,
                        {"ok": False, "error": "任务运行中，请先停止后再清理邀请码"},
                    )
                    return
                body = self._read_json_body()
                mode = str(body.get("mode") or "all").strip().lower()
                code = str(body.get("code") or "").strip()
                res = self.app.clear_referrals(mode=mode, code=code)
                self._send_json(200, res)

            else:
                self._send_json(404, {"error": "Not found"})
        except Exception as exc:
            self._send_json(500, {"error": str(exc)})


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Asari AI Registration Console Server")
    parser.add_argument("--host", default="127.0.0.1", help="Bind host (default: 127.0.0.1)")
    parser.add_argument("-p", "--port", type=int, default=18888, help="Bind port (default: 18888)")
    parser.add_argument(
        "--data-dir",
        default=None,
        help="Directory for config.json and accounts.json (default: script directory)",
    )
    parser.add_argument(
        "--open",
        action="store_true",
        help="Open console URL in default web browser on startup",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> None:
    args = parse_args(argv)
    base_dir = Path(__file__).resolve().parent
    data_dir = Path(args.data_dir).resolve() if args.data_dir else base_dir
    state = AppState(base_dir=base_dir, data_dir=data_dir)
    server = ConsoleHTTPServer((args.host, args.port), state)
    url = f"http://{args.host}:{args.port}/"
    state.add_log(f"Asari AI 注册控制台已启动: {url}", "success")
    print(f"Asari AI Console listening at {url}", flush=True)

    if args.open:
        threading.Timer(0.4, lambda: webbrowser.open(url)).start()

    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\n正在关闭控制台服务...", flush=True)
    finally:
        server.server_close()


if __name__ == "__main__":
    main()

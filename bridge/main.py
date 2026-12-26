import os
import re
import json
import hashlib
import secrets
import string
import subprocess
import threading
import time
import unicodedata
from datetime import datetime, timedelta, timezone
from pathlib import Path
from urllib.parse import quote, urlparse

import httpx
from bson import ObjectId
from fastapi import Body, Depends, FastAPI, Header, HTTPException
from pydantic import BaseModel
from pymongo import MongoClient

app = FastAPI(title="Overleaf CE <-> GitLab CE Bridge")

BASE_DIR = Path("/var/lib/bridge")
WORK_DIR = BASE_DIR / "repos"
MAPPINGS_FILE = BASE_DIR / "mappings.json"
OVERLEAF_TOKENS_FILE = BASE_DIR / "overleaf_tokens.json"
GITLAB_TOKENS_FILE = BASE_DIR / "gitlab_tokens.json"

WORK_DIR.mkdir(parents=True, exist_ok=True)
sync_lock = threading.Lock()

MONGO_URI = os.environ.get("MONGO_URI", "mongodb://mongo:27017")
MONGO_DB = os.environ.get("MONGO_DB", "sharelatex")
OVERLEAF_GIT_INTERNAL_URL = re.sub(r"/git/?$", "", os.environ.get("OVERLEAF_GIT_INTERNAL_URL", "http://git-bridge:8000").rstrip("/"))
GITLAB_DOMAIN = os.environ.get("GITLAB_DOMAIN", "").strip()
GITLAB_API_TOKEN = os.environ.get("GITLAB_API_TOKEN", "").strip()
WEBHOOK_SECRET = os.environ.get("WEBHOOK_SECRET", "").strip()
BRIDGE_INTERNAL_URL = os.environ.get("BRIDGE_INTERNAL_URL", "http://overleaf-gitlab-bridge:8090").rstrip("/")

PAT_PREFIX = "olp_"
PAT_CHARS = string.ascii_letters + string.digits


def slugify(text: str, fallback: str) -> str:
    norm = unicodedata.normalize("NFKD", text).encode("ascii", "ignore").decode("ascii")
    slug = re.sub(r"[^a-zA-Z0-9._-]+", "-", norm).strip("-._").lower()
    return slug[:60] if slug else fallback


def load_json_file(path: Path, default):
    if path.exists():
        try:
            return json.loads(path.read_text(encoding="utf-8"))
        except Exception:
            return default
    return default


def save_json_file(path: Path, data) -> None:
    path.write_text(json.dumps(data, indent=2), encoding="utf-8")


def load_mappings() -> list[dict]:
    items = load_json_file(MAPPINGS_FILE, [])
    cleaned = []
    changed = False
    for m in items:
        url = m.get("overleaf_url", "")
        if "192.168." in url:
            changed = True
            continue
        fixed_url = re.sub(r"^(https?://git-bridge:8000)/git/([^/]+)/?$", r"\1/\2", url)
        if fixed_url != url:
            m["overleaf_url"] = fixed_url
            changed = True
        cleaned.append(m)
    if changed:
        save_json_file(MAPPINGS_FILE, cleaned)
    return cleaned


MAPPINGS: list[dict] = load_mappings()
OVERLEAF_TOKENS: dict[str, dict] = load_json_file(OVERLEAF_TOKENS_FILE, {})
GITLAB_TOKENS: dict[str, dict] = load_json_file(GITLAB_TOKENS_FILE, {})
MEMBER_SYNC_CACHE: dict[str, dict[int, int]] = {}


class MappingCreate(BaseModel):
    id: str
    overleaf_url: str
    gitlab_url: str
    gitlab_path: str = ""
    owner_id: str = ""


def get_mongo_db():
    mongo = MongoClient(MONGO_URI, serverSelectionTimeoutMS=3000)
    return mongo[MONGO_DB]


def get_or_create_overleaf_pat(owner_id: str) -> str:
    now = datetime.now(timezone.utc)
    cached = OVERLEAF_TOKENS.get(owner_id)
    if cached:
        try:
            exp = datetime.fromisoformat(cached["expires_at"])
            if exp > now + timedelta(days=7):
                return cached["token"]
        except Exception:
            pass

    db = get_mongo_db()
    raw_token = PAT_PREFIX + "".join(secrets.choice(PAT_CHARS) for _ in range(36))
    token_hash = hashlib.sha256(raw_token.encode("utf-8")).hexdigest()
    expires_at = now + timedelta(days=365)

    db.oauthAccessTokens.insert_one({
        "accessToken": token_hash,
        "accessTokenPartial": raw_token[:8],
        "user_id": ObjectId(owner_id),
        "type": "personal_access_token",
        "scope": "git_bridge",
        "createdAt": now,
        "expiresAt": expires_at,
    })

    OVERLEAF_TOKENS[owner_id] = {
        "token": raw_token,
        "expires_at": expires_at.isoformat(),
    }
    save_json_file(OVERLEAF_TOKENS_FILE, OVERLEAF_TOKENS)
    return raw_token


def build_overleaf_remote_url(mapping: dict) -> str:
    owner_id = mapping.get("owner_id", "")
    if not owner_id:
        db = get_mongo_db()
        proj = db.projects.find_one({"_id": ObjectId(mapping["id"])}, {"owner_ref": 1})
        if proj and proj.get("owner_ref"):
            owner_id = str(proj["owner_ref"])
            mapping["owner_id"] = owner_id
            save_json_file(MAPPINGS_FILE, MAPPINGS)

    if not owner_id:
        return mapping["overleaf_url"]

    pat = get_or_create_overleaf_pat(owner_id)
    parsed = urlparse(mapping["overleaf_url"])
    return f"{parsed.scheme}://git:{pat}@{parsed.netloc}{parsed.path}"


def gitlab_base_url() -> str:
    if not GITLAB_DOMAIN:
        raise RuntimeError("Brak zmiennej GITLAB_DOMAIN")
    return f"https://{GITLAB_DOMAIN}"


def gitlab_headers() -> dict:
    if not GITLAB_API_TOKEN:
        raise RuntimeError("Brak zmiennej GITLAB_API_TOKEN")
    return {"PRIVATE-TOKEN": GITLAB_API_TOKEN}


def get_or_create_gitlab_user_token(mapping: dict) -> str:
    gitlab_path = mapping.get("gitlab_path", "")
    username = gitlab_path.split("/", 1)[0] if "/" in gitlab_path else ""
    owner_email = mapping.get("owner_email", "")
    cache_key = username or owner_email

    now = datetime.now(timezone.utc)
    if cache_key and cache_key in GITLAB_TOKENS:
        cached = GITLAB_TOKENS[cache_key]
        try:
            exp = datetime.fromisoformat(cached["expires_at"])
            if exp > now + timedelta(days=7):
                return cached["token"]
        except Exception:
            pass

    if not cache_key:
        return GITLAB_API_TOKEN

    base = gitlab_base_url()
    headers = gitlab_headers()
    with httpx.Client(timeout=15.0) as client:
        params = {"username": username} if username else {"search": owner_email}
        r_user = client.get(f"{base}/api/v4/users", params=params, headers=headers)
        r_user.raise_for_status()
        users = r_user.json()
        if not users:
            return GITLAB_API_TOKEN
        gl_user_id = users[0]["id"]

        expires_date = (now + timedelta(days=360)).strftime("%Y-%m-%d")
        r_tok = client.post(
            f"{base}/api/v4/users/{gl_user_id}/impersonation_tokens",
            json={
                "name": f"overleaf-bridge-{int(now.timestamp())}",
                "scopes": ["write_repository"],
                "expires_at": expires_date,
            },
            headers=headers,
        )
        r_tok.raise_for_status()
        token = r_tok.json()["token"]

    GITLAB_TOKENS[cache_key] = {
        "token": token,
        "expires_at": (now + timedelta(days=360)).isoformat(),
    }
    save_json_file(GITLAB_TOKENS_FILE, GITLAB_TOKENS)
    return token


def auth_gitlab_clone_url(mapping: dict) -> str:
    token = get_or_create_gitlab_user_token(mapping)
    parsed = urlparse(mapping["gitlab_url"])
    return f"{parsed.scheme}://oauth2:{token}@{parsed.netloc}{parsed.path}"


def mask_secrets(text: str) -> str:
    out = text
    if GITLAB_API_TOKEN:
        out = out.replace(GITLAB_API_TOKEN, "***")
    for entry in GITLAB_TOKENS.values():
        tok = entry.get("token")
        if tok:
            out = out.replace(tok, "***")
    out = re.sub(r"olp_[A-Za-z0-9]{10,}", "olp_***", out)
    return out


def run_git(args: list[str], cwd: Path) -> str:
    res = subprocess.run(["git"] + args, cwd=cwd, capture_output=True, text=True)
    if res.returncode != 0:
        raise RuntimeError(f"Git error ({' '.join(args)}): {mask_secrets(res.stderr.strip())}")
    return res.stdout.strip()


def _resolve_remaining_conflicts(repo_dir, strategy_opt: str) -> None:
    """Domyka konflikty typu modify/delete, których nie rozwiązuje flaga -X ours/theirs."""
    unmerged = run_git(["diff", "--name-only", "--diff-filter=U"], repo_dir).splitlines()
    for path in unmerged:
        path = path.strip()
        if not path:
            continue
        try:
            run_git(["checkout", f"--{strategy_opt}", "--", path], repo_dir)
            run_git(["add", "--", path], repo_dir)
        except RuntimeError:
            run_git(["rm", "-f", "--", path], repo_dir)
    run_git(["commit", "--no-edit"], repo_dir)


def sync_pair(mapping: dict, max_retries: int = 3) -> dict:
    policy = os.getenv("CONFLICT_POLICY", "overleaf").strip().lower()
    strategy_opt = "theirs" if policy == "gitlab" else "ours"

    with sync_lock:
        repo_dir = WORK_DIR / mapping["id"]
        overleaf_remote = build_overleaf_remote_url(mapping)
        gitlab_remote = auth_gitlab_clone_url(mapping)

        if not repo_dir.exists():
            repo_dir.mkdir(parents=True)
            run_git(["init", "-b", "main"], repo_dir)
            run_git(["remote", "add", "overleaf", overleaf_remote], repo_dir)
            run_git(["remote", "add", "gitlab", gitlab_remote], repo_dir)
        else:
            run_git(["remote", "set-url", "overleaf", overleaf_remote], repo_dir)
            run_git(["remote", "set-url", "gitlab", gitlab_remote], repo_dir)

        run_git(["config", "user.name", "Overleaf GitLab Bridge"], repo_dir)
        run_git(["config", "user.email", "bridge@prz.local"], repo_dir)

        if (repo_dir / ".git" / "MERGE_HEAD").exists():
            run_git(["merge", "--abort"], repo_dir)

        last_error = ""
        for attempt in range(1, max_retries + 1):
            run_git(["fetch", "overleaf"], repo_dir)
            run_git(["fetch", "gitlab"], repo_dir)
            branches = run_git(["branch", "-a"], repo_dir)

            has_ol = "remotes/overleaf/main" in branches
            has_gl = "remotes/gitlab/main" in branches

            if has_ol and has_gl:
                ol_sha = run_git(["rev-parse", "overleaf/main"], repo_dir)
                gl_sha = run_git(["rev-parse", "gitlab/main"], repo_dir)
                if ol_sha == gl_sha:
                    return {"status": "up_to_date", "id": mapping["id"], "commit": ol_sha[:7]}

            conflict_backup_branch = None

            if has_ol:
                run_git(["checkout", "-B", "main", "overleaf/main"], repo_dir)
                if has_gl:
                    try:
                        run_git(
                            ["merge", "gitlab/main", "--allow-unrelated-histories", "--no-edit"],
                            repo_dir,
                        )
                    except RuntimeError:
                        run_git(["merge", "--abort"], repo_dir)

                        ts = datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")
                        suffix = f"-r{attempt}" if attempt > 1 else ""
                        losing_side = "overleaf" if policy == "gitlab" else "gitlab"
                        conflict_backup_branch = f"conflict/{losing_side}-{ts}{suffix}"
                        run_git(
                            ["push", "gitlab", f"{losing_side}/main:refs/heads/{conflict_backup_branch}"],
                            repo_dir,
                        )

                        try:
                            run_git(
                                [
                                    "merge",
                                    "gitlab/main",
                                    "-X",
                                    strategy_opt,
                                    "--allow-unrelated-histories",
                                    "--no-edit",
                                ],
                                repo_dir,
                            )
                        except RuntimeError:
                            _resolve_remaining_conflicts(repo_dir, strategy_opt)

            elif has_gl:
                run_git(["checkout", "-B", "main", "gitlab/main"], repo_dir)
            else:
                return {"status": "empty", "detail": "Oba repozytoria są puste"}

            try:
                run_git(["push", "overleaf", "main:main"], repo_dir)
                run_git(["push", "gitlab", "main:main"], repo_dir)
                head_sha = run_git(["rev-parse", "HEAD"], repo_dir)

                result = {
                    "status": "synced_with_conflict_backup" if conflict_backup_branch else "synced",
                    "id": mapping["id"],
                    "commit": head_sha[:7],
                }
                if conflict_backup_branch:
                    result["backup_branch"] = conflict_backup_branch
                    result["winner"] = policy
                return result

            except RuntimeError as e:
                last_error = str(e)
                err_lower = last_error.lower()
                is_race = any(
                    msg in err_lower
                    for msg in ("non-fast-forward", "fetch first", "failed to push", "rejected")
                )
                if is_race and attempt < max_retries:
                    time.sleep(1.0 * attempt)
                    continue
                raise

        return {"status": "error", "id": mapping["id"], "detail": last_error}


def sanitize_gitlab_username(email: str) -> str:
    local_part = email.split("@", 1)[0]
    norm = unicodedata.normalize("NFKD", local_part).encode("ascii", "ignore").decode("ascii")
    cleaned = re.sub(r"[^a-zA-Z0-9_.-]+", "_", norm).strip("._-")
    if not cleaned or not cleaned[0].isalnum():
        cleaned = f"user_{cleaned}" if cleaned else f"user_{secrets.token_hex(3)}"
    if cleaned.endswith(".git") or cleaned.endswith(".atom"):
        cleaned = cleaned.rsplit(".", 1)[0]
    return cleaned[:40]


def ensure_gitlab_user(client: httpx.Client, user_doc: dict) -> dict | None:
    email = (user_doc.get("email") or "").strip()
    if not email:
        return None

    base = gitlab_base_url()
    headers = gitlab_headers()

    r_user = client.get(f"{base}/api/v4/users", params={"search": email}, headers=headers)
    r_user.raise_for_status()
    existing = [u for u in r_user.json() if u.get("email", "").lower() == email.lower()]
    if existing:
        return existing[0]

    base_username = sanitize_gitlab_username(email)
    first_name = (user_doc.get("first_name") or "").strip()
    last_name = (user_doc.get("last_name") or "").strip()
    display_name = f"{first_name} {last_name}".strip() or base_username

    for attempt in range(5):
        candidate = base_username if attempt == 0 else f"{base_username[:34]}_{secrets.token_hex(2)}"
        payload = {
            "email": email,
            "username": candidate,
            "name": display_name,
            "password": secrets.token_urlsafe(24),
            "skip_confirmation": True,
        }
        r_create = client.post(f"{base}/api/v4/users", json=payload, headers=headers)
        if r_create.status_code in (200, 201):
            created_user = r_create.json()
            print(f"[USER-PROVISION] Utworzono konto GitLab '{candidate}' dla {email} (Overleaf -> GitLab)")
            return created_user
        if r_create.status_code == 409 and "Username" in r_create.text:
            continue
        if r_create.status_code == 409 and "Email" in r_create.text:
            r_retry = client.get(f"{base}/api/v4/users", params={"search": email}, headers=headers)
            r_retry.raise_for_status()
            matched = [u for u in r_retry.json() if u.get("email", "").lower() == email.lower()]
            if matched:
                return matched[0]
        raise RuntimeError(f"GitLab user create error {r_create.status_code}: {r_create.text}")

    return None


def provision_gitlab_users_from_overleaf() -> int:
    if not GITLAB_DOMAIN or not GITLAB_API_TOKEN:
        return 0

    db = get_mongo_db()
    ensured = 0
    with httpx.Client(timeout=15.0) as client:
        for user_doc in db.users.find({}, {"email": 1, "first_name": 1, "last_name": 1}):
            if ensure_gitlab_user(client, user_doc):
                ensured += 1
    return ensured


def ensure_gitlab_project(client: httpx.Client, owner_id: str, user_doc: dict, project_id: str, project_name: str) -> dict | None:
    base = gitlab_base_url()
    headers = gitlab_headers()
    owner_email = user_doc["email"]

    user = ensure_gitlab_user(client, user_doc)
    if not user:
        print(f"[AUTO-PROVISION] Pominięto projekt {project_id}: nie udało się utworzyć konta GitLab dla {owner_email}.")
        return None
    user_id = user["id"]
    username = user["username"]
    repo_slug = f"{slugify(project_name, 'overleaf-project')}-{project_id[-6:]}"
    full_path = f"{username}/{repo_slug}"

    encoded_path = f"{username}%2F{repo_slug}"
    r_proj = client.get(f"{base}/api/v4/projects/{encoded_path}", headers=headers)
    if r_proj.status_code == 200:
        proj_data = r_proj.json()
    else:
        safe_display_name = re.sub(r"[^a-zA-Z0-9 _+.\-ąćęłńóśźżĄĆĘŁŃÓŚŹŻ]+", " ", project_name).strip() or "Overleaf Project"
        payload = {
            "name": f"{safe_display_name} - {project_id[-6:]}",
            "path": repo_slug,
            "visibility": "private",
            "initialize_with_readme": False,
            "description": f"Automatyczne repozytorium zsynchronizowane z Overleaf (ID: {project_id})",
        }
        r_create = client.post(f"{base}/api/v4/projects/user/{user_id}", json=payload, headers=headers)
        if r_create.status_code >= 400:
            raise RuntimeError(f"GitLab API {r_create.status_code}: {r_create.text}")
        proj_data = r_create.json()

        hook_payload = {
            "url": f"{BRIDGE_INTERNAL_URL}/webhook/gitlab",
            "push_events": True,
            "enable_ssl_verification": False,
        }
        if WEBHOOK_SECRET:
            hook_payload["token"] = WEBHOOK_SECRET
        client.post(f"{base}/api/v4/projects/{proj_data['id']}/hooks", json=hook_payload, headers=headers)

    return {
        "id": project_id,
        "overleaf_url": f"{OVERLEAF_GIT_INTERNAL_URL}/{project_id}",
        "gitlab_url": proj_data["http_url_to_repo"],
        "gitlab_path": full_path,
        "gitlab_project_id": proj_data["id"],
        "owner_email": owner_email,
        "owner_id": owner_id,
    }


def resolve_gitlab_project_id(client: httpx.Client, mapping: dict) -> int | None:
    if mapping.get("gitlab_project_id"):
        return int(mapping["gitlab_project_id"])

    gitlab_path = mapping.get("gitlab_path", "")
    if not gitlab_path:
        parsed = urlparse(mapping.get("gitlab_url", ""))
        gitlab_path = re.sub(r"\.git$", "", parsed.path.lstrip("/"))
    if not gitlab_path:
        return None

    base = gitlab_base_url()
    headers = gitlab_headers()
    encoded = quote(gitlab_path, safe="")
    r_proj = client.get(f"{base}/api/v4/projects/{encoded}", headers=headers)
    if r_proj.status_code != 200:
        return None

    gl_proj_id = int(r_proj.json()["id"])
    mapping["gitlab_project_id"] = gl_proj_id
    save_json_file(MAPPINGS_FILE, MAPPINGS)
    return gl_proj_id


def sync_project_members_for_mapping(client: httpx.Client, db, mapping: dict, force: bool = False) -> None:
    pid = mapping["id"]
    proj = db.projects.find_one(
        {"_id": ObjectId(pid)},
        {"owner_ref": 1, "collaberator_refs": 1, "readOnly_refs": 1},
    )
    if not proj:
        return

    owner_ref = proj.get("owner_ref")
    owner_gl_id: int | None = None
    if owner_ref:
        owner_doc = db.users.find_one({"_id": ObjectId(str(owner_ref))}, {"email": 1, "first_name": 1, "last_name": 1})
        if owner_doc:
            gl_owner = ensure_gitlab_user(client, owner_doc)
            if gl_owner:
                owner_gl_id = int(gl_owner["id"])

    # 20 = Reporter (tylko odczyt), 30 = Developer (odczyt, klonowanie, gałęzie, MR)
    desired_roles: dict[int, int] = {}
    role_sources = [
        (proj.get("readOnly_refs") or [], 20),
        (proj.get("collaberator_refs") or [], 30),
    ]
    for user_refs, access_level in role_sources:
        for ref in user_refs:
            user_doc = db.users.find_one(
                {"_id": ObjectId(str(ref))},
                {"email": 1, "first_name": 1, "last_name": 1},
            )
            if not user_doc:
                continue
            gl_user = ensure_gitlab_user(client, user_doc)
            if not gl_user:
                continue
            gl_uid = int(gl_user["id"])
            if owner_gl_id and gl_uid == owner_gl_id:
                continue
            desired_roles[gl_uid] = access_level

    if not force and MEMBER_SYNC_CACHE.get(pid) == desired_roles:
        return

    gl_proj_id = resolve_gitlab_project_id(client, mapping)
    if not gl_proj_id:
        return

    base = gitlab_base_url()
    headers = gitlab_headers()
    r_members = client.get(f"{base}/api/v4/projects/{gl_proj_id}/members", headers=headers)
    r_members.raise_for_status()
    current_members = {
        int(m["id"]): int(m["access_level"])
        for m in r_members.json()
        if not owner_gl_id or int(m["id"]) != owner_gl_id
    }

    for gl_uid, target_level in desired_roles.items():
        if gl_uid not in current_members:
            r_add = client.post(
                f"{base}/api/v4/projects/{gl_proj_id}/members",
                json={"user_id": gl_uid, "access_level": target_level},
                headers=headers,
            )
            r_add.raise_for_status()
            print(f"[MEMBER-SYNC] Dodano user_id={gl_uid} (role={target_level}) do {mapping.get('gitlab_path', pid)}")
        elif current_members[gl_uid] != target_level:
            r_upd = client.put(
                f"{base}/api/v4/projects/{gl_proj_id}/members/{gl_uid}",
                json={"access_level": target_level},
                headers=headers,
            )
            r_upd.raise_for_status()
            print(f"[MEMBER-SYNC] Zaktualizowano rolę user_id={gl_uid} -> {target_level} w {mapping.get('gitlab_path', pid)}")

    for gl_uid in current_members:
        if gl_uid not in desired_roles:
            r_del = client.delete(
                f"{base}/api/v4/projects/{gl_proj_id}/members/{gl_uid}",
                headers=headers,
            )
            r_del.raise_for_status()
            print(f"[MEMBER-SYNC] Usunięto user_id={gl_uid} z {mapping.get('gitlab_path', pid)}")

    MEMBER_SYNC_CACHE[pid] = dict(desired_roles)


def sync_all_project_members() -> None:
    if not GITLAB_DOMAIN or not GITLAB_API_TOKEN or not MAPPINGS:
        return

    db = get_mongo_db()
    with httpx.Client(timeout=15.0) as client:
        for m in list(MAPPINGS):
            try:
                sync_project_members_for_mapping(client, db, m)
            except Exception as e:
                print(f"[MEMBER-SYNC ERROR] {m['id']}: {e}")


def discover_new_overleaf_projects() -> list[dict]:
    if not GITLAB_DOMAIN or not GITLAB_API_TOKEN:
        return []

    created = []
    known_ids = {m["id"] for m in MAPPINGS}
    db = get_mongo_db()

    with httpx.Client(timeout=15.0) as client:
        for proj in db.projects.find({"$or": [{"trashed": {"$exists": False}}, {"trashed": {"$size": 0}}]}):
            pid = str(proj["_id"])
            if pid in known_ids:
                continue
            owner_ref = proj.get("owner_ref")
            if not owner_ref:
                continue
            owner_id = str(owner_ref)
            user_doc = db.users.find_one({"_id": ObjectId(owner_id)}, {"email": 1, "first_name": 1, "last_name": 1})
            if not user_doc or not user_doc.get("email"):
                continue

            mapping = ensure_gitlab_project(client, owner_id, user_doc, pid, proj.get("name", "projekt"))
            if mapping:
                MAPPINGS.append(mapping)
                save_json_file(MAPPINGS_FILE, MAPPINGS)
                known_ids.add(pid)
                created.append(mapping)
                print(f"[AUTO-PROVISION] Połączono projekt Overleaf '{proj.get('name')}' ({pid}) -> {mapping['gitlab_path']}")
                try:
                    sync_project_members_for_mapping(client, db, mapping, force=True)
                except Exception as e:
                    print(f"[MEMBER-SYNC ERROR] {pid}: {e}")
    return created



def verify_bridge_token(x_gitlab_token: str | None = Header(default=None)):
    if WEBHOOK_SECRET and x_gitlab_token != WEBHOOK_SECRET:
        raise HTTPException(status_code=401, detail="Unauthorized")


@app.get("/health")
def health():
    return {"status": "ok", "mappings": len(MAPPINGS)}


@app.get("/mappings", dependencies=[Depends(verify_bridge_token)])
def list_mappings():
    return {"count": len(MAPPINGS), "items": MAPPINGS}


@app.post("/mappings", dependencies=[Depends(verify_bridge_token)])
def add_mapping(item: MappingCreate):
    MAPPINGS[:] = [m for m in MAPPINGS if m["id"] != item.id]
    MAPPINGS.append(item.model_dump())
    save_json_file(MAPPINGS_FILE, MAPPINGS)
    return {"added": item.id, "total": len(MAPPINGS)}


@app.post("/discover", dependencies=[Depends(verify_bridge_token)])
def trigger_discovery():
    try:
        created = discover_new_overleaf_projects()
        return {"discovered": len(created), "items": created}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))


@app.post("/sync/{mapping_id}", dependencies=[Depends(verify_bridge_token)])
def trigger_sync(mapping_id: str):
    for m in MAPPINGS:
        if m["id"] == mapping_id:
            try:
                db = get_mongo_db()
                with httpx.Client(timeout=15.0) as client:
                    sync_project_members_for_mapping(client, db, m, force=True)
                return sync_pair(m)
            except Exception as e:
                raise HTTPException(status_code=500, detail=str(e))
    raise HTTPException(status_code=404, detail="Nie znaleziono mapowania")


@app.post("/webhook/gitlab", dependencies=[Depends(verify_bridge_token)])
def gitlab_webhook(payload: dict = Body(...)):
    path_with_ns = payload.get("project", {}).get("path_with_namespace", "")
    repo_http_url = payload.get("project", {}).get("git_http_url", "")
    results = []
    for m in MAPPINGS:
        if (path_with_ns and path_with_ns == m.get("gitlab_path")) or (
            path_with_ns and f"/{path_with_ns}.git" in m.get("gitlab_url", "")
        ) or (repo_http_url and repo_http_url == m.get("gitlab_url")):
            results.append(sync_pair(m))
    return {"webhook_processed": len(results), "results": results}


def background_poller():
    poll_interval = int(os.getenv("POLL_INTERVAL", "30"))
    project_delay = float(os.getenv("POLL_PROJECT_DELAY", "2.0"))
    backoff_base = int(os.getenv("POLL_429_BACKOFF", "60"))
    backoff_max = int(os.getenv("POLL_429_BACKOFF_MAX", "300"))
    rate_limit_hits = 0

    while True:
        try:
            provision_gitlab_users_from_overleaf()
            discover_new_overleaf_projects()
            sync_all_project_members()
        except Exception as e:
            print(f"[DISCOVERY ERROR] {e}", flush=True)

        mappings = list(MAPPINGS)
        hit_rate_limit = False
        up_to_date = 0
        synced = 0
        errors = 0

        for idx, m in enumerate(mappings):
            try:
                res = sync_pair(m)
                status = res.get("status") if isinstance(res, dict) else None
                if status == "up_to_date":
                    up_to_date += 1
                elif status in ("synced", "synced_with_conflict_backup"):
                    synced += 1
                    print(f"[POLLER] {m['id']}: {res}", flush=True)
                elif status is not None:
                    print(f"[POLLER] {m['id']}: {res}", flush=True)
            except Exception as e:
                errors += 1
                err_text = str(e)
                print(f"[POLLER ERROR] {m['id']}: {err_text}", flush=True)
                if "429" in err_text or "rate limit" in err_text.lower():
                    hit_rate_limit = True
                    rate_limit_hits += 1
                    break

            if idx < len(mappings) - 1 and project_delay > 0:
                time.sleep(project_delay)

        if hit_rate_limit:
            sleep_s = min(backoff_base * (2 ** (rate_limit_hits - 1)), backoff_max)
            print(
                f"[POLLER BACKOFF] HTTP 429 (próba #{rate_limit_hits}) — "
                f"przerywam cykl i czekam {sleep_s}s",
                flush=True,
            )
        else:
            rate_limit_hits = 0
            sleep_s = poll_interval
            print(
                f"[POLLER] cykl: total={len(mappings)} up_to_date={up_to_date} "
                f"synced={synced} errors={errors} next={sleep_s}s",
                flush=True,
            )

        time.sleep(sleep_s)


@app.on_event("startup")
def start_poller():
    threading.Thread(target=background_poller, daemon=True).start()

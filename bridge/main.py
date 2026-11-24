import os
import json
import subprocess
import threading
import time
from pathlib import Path
from fastapi import FastAPI, HTTPException, Request
from pydantic import BaseModel

app = FastAPI(title="Overleaf CE <-> GitLab CE Bridge")

BASE_DIR = Path("/var/lib/bridge")
WORK_DIR = BASE_DIR / "repos"
MAPPINGS_FILE = BASE_DIR / "mappings.json"

WORK_DIR.mkdir(parents=True, exist_ok=True)
sync_lock = threading.Lock()

def load_mappings() -> list[dict]:
    if MAPPINGS_FILE.exists():
        try:
            return json.loads(MAPPINGS_FILE.read_text(encoding="utf-8"))
        except Exception:
            return []
    return []

def save_mappings(items: list[dict]) -> None:
    MAPPINGS_FILE.write_text(json.dumps(items, indent=2), encoding="utf-8")

MAPPINGS: list[dict] = load_mappings()

class MappingCreate(BaseModel):
    id: str
    overleaf_url: str
    gitlab_url: str

def run_git(args: list[str], cwd: Path) -> str:
    res = subprocess.run(["git"] + args, cwd=cwd, capture_output=True, text=True)
    if res.returncode != 0:
        raise RuntimeError(f"Git error ({' '.join(args)}): {res.stderr.strip()}")
    return res.stdout.strip()

def sync_pair(mapping: dict) -> dict:
    with sync_lock:
        repo_dir = WORK_DIR / mapping["id"]
        if not repo_dir.exists():
            repo_dir.mkdir(parents=True)
            run_git(["init", "-b", "main"], repo_dir)
            run_git(["remote", "add", "overleaf", mapping["overleaf_url"]], repo_dir)
            run_git(["remote", "add", "gitlab", mapping["gitlab_url"]], repo_dir)

        run_git(["fetch", "overleaf"], repo_dir)
        run_git(["fetch", "gitlab"], repo_dir)
        branches = run_git(["branch", "-a"], repo_dir)

        if "remotes/overleaf/main" in branches:
            run_git(["checkout", "-B", "main", "overleaf/main"], repo_dir)
            if "remotes/gitlab/main" in branches:
                try:
                    run_git(["merge", "gitlab/main", "--allow-unrelated-histories", "--no-edit"], repo_dir)
                except RuntimeError as e:
                    run_git(["merge", "--abort"], repo_dir)
                    return {"status": "conflict", "detail": str(e)}
        elif "remotes/gitlab/main" in branches:
            run_git(["checkout", "-B", "main", "gitlab/main"], repo_dir)
        else:
            return {"status": "empty", "detail": "Oba repozytoria są puste"}

        run_git(["push", "overleaf", "main:main"], repo_dir)
        run_git(["push", "gitlab", "main:main"], repo_dir)
        return {"status": "synced", "id": mapping["id"]}

@app.get("/mappings")
def list_mappings():
    return {"count": len(MAPPINGS), "items": [{"id": m["id"]} for m in MAPPINGS]}

@app.post("/mappings")
def add_mapping(item: MappingCreate):
    MAPPINGS[:] = [m for m in MAPPINGS if m["id"] != item.id]
    MAPPINGS.append(item.model_dump())
    save_mappings(MAPPINGS)
    return {"added": item.id, "total": len(MAPPINGS)}

@app.post("/sync/{mapping_id}")
def trigger_sync(mapping_id: str):
    for m in MAPPINGS:
        if m["id"] == mapping_id:
            try:
                return sync_pair(m)
            except Exception as e:
                raise HTTPException(status_code=500, detail=str(e))
    raise HTTPException(status_code=404, detail="Nie znaleziono mapowania")

@app.post("/webhook/gitlab")
async def gitlab_webhook(request: Request):
    if os.environ.get("WEBHOOK_SECRET") and request.headers.get("X-Gitlab-Token") != os.environ["WEBHOOK_SECRET"]:
        raise HTTPException(status_code=401, detail="Bad token")
    payload = await request.json()
    repo_http_url = payload.get("project", {}).get("git_http_url", "")
    results = []
    for m in MAPPINGS:
        repo_path = repo_http_url.split(":8929/")[-1] if ":8929/" in repo_http_url else ""
        if repo_path and repo_path in m["gitlab_url"]:
            results.append(sync_pair(m))
    return {"webhook_processed": len(results), "results": results}

def background_poller():
    while True:
        time.sleep(15)
        for m in MAPPINGS:
            try:
                sync_pair(m)
            except Exception as e:
                print(f"[POLLER ERROR] {m['id']}: {e}")

@app.on_event("startup")
def start_poller():
    threading.Thread(target=background_poller, daemon=True).start()

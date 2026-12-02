#!/usr/bin/env python3
"""claude-session-transfer (version 0.1.0)

Moves Claude Desktop "Code tab" session cards from one Claude account to
another on the same computer, so the sidebar shows your old sessions after
you sign in with a different email.

UNOFFICIAL. Not affiliated with Anthropic. Relies on the app's private file
format, which may change with updates.

Cross-platform twin of claude-session-transfer.ps1 with the same commands and
rules. Python 3.8+, standard library only, no network access.

    python claude_session_transfer.py help
"""
import datetime as _dt
import hashlib
import io
import json
import os
import re
import shutil
import subprocess
import sys
import uuid as _uuid
import zipfile

VERSION = "0.1.0"
TOOL_NAME = "claude-session-transfer"
UUID_RE = re.compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
TOKEN_RE = re.compile(r'"[^"\\]*(?:\\.[^"\\]*)*"|[{}\[\],:]')
ACCOUNT_FIELD_REPLACEMENTS = {"enabledMcpTools": "{}", "remoteMcpServersConfig": "[]", "connectorKeyHolders": "{}"}
ACCOUNT_FIELD_REMOVALS = ["bridgeSessionIds"]
CLI_PATH_MARKERS = ["\\claude-code\\", "\\.local\\bin\\", "\\.local\\share\\claude\\", "\\node_modules\\", "\\npm\\"]

REASON_TEXT = {
    "unreadable": "the card file is damaged or unreadable",
    "id-mismatch": "the file name and the session ID inside don't match",
    "archived": "archived (add --archived to include it)",
    "deleted-in-source": "it was deleted in the old account",
    "exists": "already in the new account",
    "deleted-in-target": "it was deleted in the new account",
    "no-transcript": "conversation file not found under .claude/projects (it may have been cleaned up)",
    "bad-entry": "damaged or unexpected entry in the export file",
}


# ---------------------------------------------------------------------------
# Output and errors
# ---------------------------------------------------------------------------

class UserError(Exception):
    def __init__(self, msg, code=1):
        super().__init__(msg)
        self.code = code


def say(s=""):
    print(s, flush=True)


def fail(msg, code=1):
    raise UserError(msg, code)


def stamp():
    n = _dt.datetime.now()
    return n.strftime("%Y%m%d-%H%M%S-") + "%03d" % (n.microsecond // 1000)


def now_iso():
    return _dt.datetime.now().astimezone().isoformat()


def format_ms(ms):
    try:
        if not ms:
            return "unknown date"
        return _dt.datetime.fromtimestamp(int(ms) / 1000).strftime("%Y-%m-%d %H:%M")
    except Exception:
        return "unknown date"


def format_title(t, maxlen=70):
    if not t:
        return "(untitled)"
    s = re.sub(r"[\x00-\x1F\x7F]", " ", str(t)).strip()
    if len(s) > maxlen:
        s = s[: maxlen - 3] + "..."
    return s


# ---------------------------------------------------------------------------
# Command-line parsing (same syntax as the PowerShell version)
# ---------------------------------------------------------------------------

VALUE_OPTIONS = ["from", "to", "only", "root", "manifest", "out", "file", "map"]
FLAG_OPTIONS = ["apply", "archived", "keep-account-fields", "groups", "help"]


def parse_args(argv):
    r = {"command": None, "opts": {}, "map": []}
    i = 0
    while i < len(argv):
        a = argv[i]
        m = re.match(r"^--?([A-Za-z][A-Za-z-]*)(?:=(.*))?$", a)
        if m:
            name = m.group(1).lower()
            inline = m.group(2)
            if name == "h":
                name = "help"
            if name in FLAG_OPTIONS:
                r["opts"][name] = True
            elif name in VALUE_OPTIONS:
                if inline is not None:
                    val = inline
                else:
                    i += 1
                    if i >= len(argv):
                        fail("The option --%s needs a value after it." % name)
                    val = argv[i]
                if name == "map":
                    r["map"].append(val)
                else:
                    r["opts"][name] = val
            else:
                fail("Unknown option '%s'. Run the 'help' command to see the options." % a)
        elif not r["command"]:
            r["command"] = a.lower()
        else:
            fail("Unexpected extra word '%s'. Run the 'help' command to see how to use this tool." % a)
        i += 1
    return r


# ---------------------------------------------------------------------------
# Locations (discovered at runtime). CST_* variables are test hooks only.
# ---------------------------------------------------------------------------

def test_mode():
    return os.environ.get("CST_TEST_MODE") == "1"


def user_home():
    return os.path.expanduser("~")


def claude_home():
    if os.environ.get("CST_CLAUDE_HOME"):
        return os.environ["CST_CLAUDE_HOME"]
    if test_mode():
        fail("Test mode needs CST_CLAUDE_HOME.")
    if os.environ.get("CLAUDE_CONFIG_DIR"):
        return os.environ["CLAUDE_CONFIG_DIR"]
    return os.path.join(user_home(), ".claude")


def tool_home():
    if os.environ.get("CST_HOME"):
        return os.environ["CST_HOME"]
    if test_mode():
        fail("Test mode needs CST_HOME.")
    return os.path.join(user_home(), "ClaudeSessionTransfer")


def app_roots(opts):
    if opts.get("root"):
        p = os.path.abspath(opts["root"])
        if not os.path.isdir(os.path.join(p, "claude-code-sessions")):
            fail("The folder '%s' has no 'claude-code-sessions' folder inside it." % p)
        return [p]
    if os.environ.get("CST_APPDATA_ROOTS"):
        return [os.path.abspath(x) for x in os.environ["CST_APPDATA_ROOTS"].split(";") if x]
    if test_mode():
        fail("Test mode needs CST_APPDATA_ROOTS.")
    cands = []
    la, ra, h = os.environ.get("LOCALAPPDATA"), os.environ.get("APPDATA"), user_home()
    if la:
        cd = os.path.join(la, "Claude-Data")
        if os.path.isdir(cd):
            cands += sorted(os.path.join(cd, d) for d in os.listdir(cd) if d.startswith("claude_"))
            cands.append(cd)
        cands.append(os.path.join(la, "Claude"))
    if ra:
        cands.append(os.path.join(ra, "Claude"))
    mac = os.path.join(h, "Library", "Application Support")
    cands.append(os.path.join(mac, "Claude"))
    mcd = os.path.join(mac, "Claude-Data")
    if os.path.isdir(mcd):
        cands += sorted(os.path.join(mcd, d) for d in os.listdir(mcd) if d.startswith("claude_"))
    cands.append(os.path.join(h, ".config", "Claude"))
    found = []
    for c in cands:
        c = os.path.abspath(c)
        if os.path.isdir(os.path.join(c, "claude-code-sessions")) and c not in found:
            found.append(c)
    return found


def _subdirs(p):
    try:
        return sorted(d for d in os.listdir(p) if os.path.isdir(os.path.join(p, d)))
    except OSError:
        return []


def org_folders(roots):
    out = []
    for root in roots:
        sess = os.path.join(root, "claude-code-sessions")
        for acct in _subdirs(sess):
            for org in _subdirs(os.path.join(sess, acct)):
                out.append({"root": root, "sessions_dir": sess, "account": acct, "org": org,
                            "path": os.path.join(sess, acct, org), "key": "%s/%s" % (acct, org)})
    return out


def empty_accounts(root):
    sess = os.path.join(root, "claude-code-sessions")
    return [a for a in _subdirs(sess) if not _subdirs(os.path.join(sess, a))]


def pick_workspace_message(orgs, label, typed):
    """One ready-to-copy line per workspace, the one with the most sessions first."""
    infos = sorted((org_info(o) for o in orgs), key=lambda i: i["total"], reverse=True)
    acct = infos[0]["org"]["account"][:8]
    lines = ["Account %s has more than one workspace on this computer. Pick one:" % acct, ""]
    for i in infos:
        n = "%d session%s" % (i["total"], "" if i["total"] == 1 else "s")
        if i["newest"]:
            n += ", newest " + format_ms(i["newest"])
        lines.append("  --%s %s/%s    %s" % (label, acct, i["org"]["org"][:8], n))
    lines.append("")
    if label == "to":
        lines.append("Copy the new account's line (in 'list' it is usually marked likely current) into your command in place of --to %s." % typed)
    else:
        lines.append("Copy the line with your sessions into your command in place of --%s %s." % (label, typed))
    return "\n".join(lines)


def resolve_org(spec, orgs, label):
    if not spec:
        fail("Please say which account to use with --%s. Run the 'list' command to see them." % label)
    parts = re.split(r"[\\/]", spec.strip().strip("/\\"))
    a = parts[0].lower()
    o = parts[1].lower() if len(parts) > 1 else None
    if len(a) < 4:
        fail("The account ID '%s' is too short. Use at least the first 8 characters shown by 'list'." % spec)
    by_acct = [x for x in orgs if x["account"].lower().startswith(a)]
    if not by_acct:
        fail("No account folder starts with '%s'. Run the 'list' command to see the accounts on this computer.\n"
             "If you just signed in with this account, open the Code tab once, quit Claude completely, and try again." % parts[0])
    acct_ids = sorted(set(x["account"] for x in by_acct))
    if len(acct_ids) > 1:
        fail("'%s' matches more than one account (%s). Type more of the ID." % (parts[0], ", ".join(acct_ids)))
    m = [x for x in by_acct if x["org"].lower().startswith(o)] if o else by_acct
    if not m:
        fail("Account %s has no org folder starting with '%s'. Run the 'list' command." % (acct_ids[0], parts[1]))
    if len(m) > 1:
        org_ids = sorted(set(x["org"] for x in m))
        if len(org_ids) > 1:
            fail(pick_workspace_message(m, label, parts[0]))
        fail("This account appears in more than one Claude data folder: %s.\nPick one with --root <folder>."
             % ", ".join(x["root"] for x in m))
    return m[0]


# ---------------------------------------------------------------------------
# Is the Claude desktop app running?
# ---------------------------------------------------------------------------

def claude_process_paths():
    if test_mode():
        v = os.environ.get("CST_TEST_FAKE_PROCESSES", "")
        return [x for x in v.split(";") if x]
    paths = []
    try:
        if os.name == "nt":
            cmd = ["powershell", "-NoProfile", "-NonInteractive", "-Command",
                   "Get-Process -Name claude -ErrorAction SilentlyContinue | ForEach-Object { if ($_.Path) { $_.Path } else { '<unknown>' } }"]
            out = subprocess.run(cmd, capture_output=True, text=True, timeout=60).stdout
            paths = [l.strip() for l in out.splitlines() if l.strip()]
        else:
            out = subprocess.run(["ps", "-axo", "comm="], capture_output=True, text=True, timeout=60).stdout
            for l in out.splitlines():
                l = l.strip()
                if not l:
                    continue
                if "/Claude.app/" in l or os.path.basename(l).lower() == "claude":
                    paths.append(l)
    except Exception:
        return ["<unknown>"]  # can't tell: be safe
    return paths


def is_desktop_app_path(path):
    if not path or path == "<unknown>":
        return True
    l = path.lower().replace("/", "\\")
    return not any(m in l for m in CLI_PATH_MARKERS)


def assert_app_closed():
    app = [p for p in claude_process_paths() if is_desktop_app_path(p)]
    if app:
        fail("The Claude desktop app is still running (%d process(es)). Nothing was changed.\n"
             "Please quit it completely:\n"
             "  1. In Claude, open the menu and choose Quit (closing the window is not enough).\n"
             "  2. Check the system tray (bottom-right, near the clock) or the macOS menu bar. If there is a Claude icon, choose Quit there.\n"
             "  3. Run this command again." % len(app), 2)


# ---------------------------------------------------------------------------
# Cards. Only titles, folders and dates are ever printed.
# ---------------------------------------------------------------------------

def decode_card_bytes(b):
    if not b or b[0] == 0:
        return None
    t = b.decode("utf-8")  # strict
    if t.startswith("\ufeff"):
        t = t[1:]
    return t


def read_card(path):
    name = os.path.basename(path)
    c = {"file": path, "file_name": name, "ok": False,
         "uuid": re.sub(r"\.json$", "", re.sub(r"^local_", "", name)),
         "session_id": None, "cli": None, "title": None, "cwd": None, "origin_cwd": None,
         "archived": False, "activity": 0}
    try:
        with open(path, "rb") as f:
            t = decode_card_bytes(f.read())
        if t is None:
            return c
        j = json.loads(t)
        if not isinstance(j, dict) or not j.get("sessionId"):
            return c
        c["session_id"] = str(j["sessionId"])
        c["cli"] = str(j["cliSessionId"]) if j.get("cliSessionId") else None
        c["title"] = str(j["title"]) if j.get("title") else None
        c["cwd"] = str(j["cwd"]) if j.get("cwd") else None
        c["origin_cwd"] = str(j["originCwd"]) if j.get("originCwd") else None
        c["archived"] = j.get("isArchived") is True
        try:
            c["activity"] = int(j.get("lastActivityAt") or 0)
        except Exception:
            c["activity"] = 0
        c["ok"] = True
    except Exception:
        pass
    return c


def cards_in(d):
    try:
        names = sorted(n for n in os.listdir(d) if n.startswith("local_") and n.endswith(".json") and os.path.isfile(os.path.join(d, n)))
    except OSError:
        names = []
    return [read_card(os.path.join(d, n)) for n in names]


def tombstones(d):
    try:
        return {n[len("deleted_"):].lower() for n in os.listdir(d) if n.startswith("deleted_") and os.path.isfile(os.path.join(d, n))}
    except OSError:
        return set()


def transcript_index():
    h = {}
    p = os.path.join(claude_home(), "projects")
    for d in _subdirs(p):
        dp = os.path.join(p, d)
        try:
            for n in os.listdir(dp):
                if n.endswith(".jsonl") and os.path.isfile(os.path.join(dp, n)):
                    h[n[:-6].lower()] = os.path.join(dp, n)
        except OSError:
            pass
    return h


def slug(p):
    return re.sub(r"[^A-Za-z0-9]", "-", p or "")


def norm_path(p):
    return (p or "").replace("/", "\\").rstrip("\\").lower()


def under_folder(path, folder):
    if not path:
        return False
    p, f = norm_path(path), norm_path(folder)
    return p == f or p.startswith(f + "\\")


# ---------------------------------------------------------------------------
# Byte-preserving edits of top-level JSON members (same algorithm as .ps1)
# ---------------------------------------------------------------------------

def top_level_members(s):
    ms = list(TOKEN_RE.finditer(s))
    n = len(ms)
    if n == 0 or ms[0].group() != "{":
        raise ValueError("Card is not a JSON object.")
    members = []
    k = 1
    while k < n:
        t = ms[k]
        if t.group() == "}":
            break
        if t.group()[0] != '"':
            raise ValueError("Unexpected JSON layout (key).")
        key = t
        if ms[k + 1].group() != ":":
            raise ValueError("Unexpected JSON layout (colon).")
        vs = ms[k + 1].start() + 1
        while vs < len(s) and s[vs].isspace():
            vs += 1
        k += 2
        vt = ms[k]
        if vt.start() == vs and vt.group() in ("{", "["):
            depth = 0
            while True:
                v = ms[k].group()
                if v in ("{", "["):
                    depth += 1
                elif v in ("}", "]"):
                    depth -= 1
                    if depth == 0:
                        break
                k += 1
            ve = ms[k].start() + 1
            k += 1
        elif vt.start() == vs and vt.group()[0] == '"':
            ve = vt.end()
            k += 1
        else:
            ve = vt.start()
            while ve > vs and s[ve - 1].isspace():
                ve -= 1
        sep = ms[k]
        members.append({"name": key.group()[1:-1], "key_start": key.start(), "value_start": vs,
                        "value_end": ve, "sep_index": sep.start(), "sep_is_comma": sep.group() == ","})
        if sep.group() == ",":
            k += 1
        elif sep.group() == "}":
            break
        else:
            raise ValueError("Unexpected JSON layout (separator).")
    return members


def edit_top_level_json(s, replace, remove):
    if replace:
        for m in sorted((m for m in top_level_members(s) if m["name"] in replace), key=lambda m: m["value_start"], reverse=True):
            s = s[: m["value_start"]] + replace[m["name"]] + s[m["value_end"]:]
    for name in remove or []:
        members = top_level_members(s)
        for i, m in enumerate(members):
            if m["name"] != name:
                continue
            if m["sep_is_comma"]:
                s = s[: m["key_start"]] + s[members[i + 1]["key_start"]:]
            elif i > 0:
                s = s[: members[i - 1]["sep_index"]] + s[m["value_end"]:]
            else:
                s = s[: m["key_start"]] + s[m["value_end"]:]
            break
    json.loads(s)  # must still be valid JSON
    return s


def json_compact(o):
    return json.dumps(o, ensure_ascii=False, separators=(",", ":"))


def card_bytes_for_target(raw, keep_account_fields, maps):
    if keep_account_fields and not maps:
        return raw
    text = decode_card_bytes(raw)
    replace, remove = {}, []
    if not keep_account_fields:
        for m in top_level_members(text):
            if m["name"] in ACCOUNT_FIELD_REPLACEMENTS:
                replace[m["name"]] = ACCOUNT_FIELD_REPLACEMENTS[m["name"]]
        remove = list(ACCOUNT_FIELD_REMOVALS)
    if maps:
        j = json.loads(text)
        for f in ("cwd", "originCwd", "gitAnchorsFolderRealpath"):
            v = j.get(f)
            if isinstance(v, str):
                nv = map_path(v, maps)
                if nv != v:
                    replace[f] = json.dumps(nv, ensure_ascii=False)
        fp = j.get("folderPlace")
        if isinstance(fp, dict):
            changed = False
            for sub in ("cwd", "realPath"):
                if isinstance(fp.get(sub), str):
                    nv = map_path(fp[sub], maps)
                    if nv != fp[sub]:
                        fp[sub] = nv
                        changed = True
            if changed:
                replace["folderPlace"] = json_compact(fp)
    return edit_top_level_json(text, replace, remove).encode("utf-8")


# ---------------------------------------------------------------------------
# Path mapping (--map OLD=NEW)
# ---------------------------------------------------------------------------

def parse_maps(raw):
    out = []
    for m in raw or []:
        if not m:
            continue
        i = m.find("=")
        if i < 1 or i == len(m) - 1:
            fail("The --map value '%s' should look like OLD=NEW, for example C:\\Users\\alice=C:\\Users\\bob" % m)
        out.append({"old": m[:i].rstrip("\\/"), "new": m[i + 1:].rstrip("\\/")})
    return sorted(out, key=lambda x: len(x["old"]), reverse=True)


def map_path(p, maps):
    if not p:
        return p
    for m in maps:
        old = m["old"]
        if len(p) >= len(old) and p[: len(old)].lower() == old.lower() and (len(p) == len(old) or p[len(old)] in "\\/"):
            rest, new = p[len(old):], m["new"]
            if "/" in new and "\\" not in new:
                rest = rest.replace("\\", "/")
            elif "\\" in new:
                rest = rest.replace("/", "\\")
            return new + rest
    return p


# ---------------------------------------------------------------------------
# Files: hashing, safe writes, zips, manifests
# ---------------------------------------------------------------------------

def sha256_bytes(b):
    return hashlib.sha256(b).hexdigest()


def sha256_file(p):
    with open(p, "rb") as f:
        return sha256_bytes(f.read())


def write_new_file(path, data):
    with open(path, "xb") as f:  # "x": never overwrite
        f.write(data)


def write_file_atomic(path, text):
    tmp = path + ".cst-tmp"
    with open(tmp, "w", encoding="utf-8", newline="") as f:
        f.write(text)
    os.replace(tmp, path)


def new_backup_zip(orgs, label):
    d = os.path.join(tool_home(), "backups")
    os.makedirs(d, exist_ok=True)
    zp = os.path.join(d, "backup-%s-%s.zip" % (stamp(), label))
    count, seen = 0, set()
    with zipfile.ZipFile(zp, "x", zipfile.ZIP_DEFLATED) as z:
        for org in orgs:
            if org["path"] in seen:
                continue
            seen.add(org["path"])
            base = os.path.abspath(org["sessions_dir"])
            for dp, _, files in os.walk(org["path"]):
                for n in sorted(files):
                    if n.endswith(".cst-tmp"):
                        continue
                    fp = os.path.join(dp, n)
                    z.write(fp, os.path.relpath(fp, base).replace("\\", "/"))
                    count += 1
    return zp, count


def new_run_dir(kind):
    d = os.path.join(tool_home(), "runs", "%s-%s" % (stamp(), kind))
    os.makedirs(d, exist_ok=True)
    return d


def save_manifest(run_dir, m):
    with open(os.path.join(run_dir, "manifest.json"), "w", encoding="utf-8", newline="") as f:
        json.dump(m, f, indent=2, ensure_ascii=False)


def new_manifest(kind, dst):
    return {"tool": TOOL_NAME, "version": VERSION, "kind": kind, "status": "in-progress",
            "createdAt": now_iso(), "finishedAt": None, "undoneAt": None,
            "from": None, "to": dst["key"], "targetDir": dst["path"], "claudeHome": claude_home(),
            "backupZip": None, "keepAccountFields": False, "addedFiles": [], "createdDirs": [],
            "archivedIdx": None, "groups": None, "configPath": None, "configBackup": None,
            "configWrittenSha256": None}


def read_json_file(p):
    with open(p, "r", encoding="utf-8-sig") as f:
        return json.load(f)


# ---------------------------------------------------------------------------
# archived-sessions.idx
# ---------------------------------------------------------------------------

def update_archived_idx(d, ids, run_dir):
    p = os.path.join(d, "archived-sessions.idx")
    rec = {"path": p, "existed": False, "originalCopy": None, "idsAdded": [], "writtenSha256": None, "note": None}
    if not ids:
        return rec
    if os.path.exists(p):
        rec["existed"] = True
        copy = os.path.join(run_dir, "archived-sessions.idx.orig")
        shutil.copyfile(p, copy)
        rec["originalCopy"] = copy
        try:
            obj = read_json_file(p)
        except Exception:
            rec["note"] = "existing index was unreadable; left unchanged"
            return rec
    else:
        obj = {"v": 1, "archived": []}
    lst = [str(x) for x in (obj.get("archived") or [])]
    added = []
    for i in ids:
        if i not in lst:
            lst.append(i)
            added.append(i)
    if not added:
        return rec
    obj["archived"] = lst
    write_file_atomic(p, json_compact(obj))
    rec["idsAdded"] = added
    rec["writtenSha256"] = sha256_file(p)
    return rec


def undo_archived_idx(rec):
    if not rec or not rec.get("idsAdded"):
        return "nothing to change"
    p = rec["path"]
    if not os.path.exists(p):
        return "index file is gone; nothing to change"
    if sha256_file(p) == rec.get("writtenSha256"):
        if rec.get("existed") and rec.get("originalCopy") and os.path.exists(rec["originalCopy"]):
            with open(rec["originalCopy"], "r", encoding="utf-8") as f:
                write_file_atomic(p, f.read())
            return "restored the original archive index"
        if not rec.get("existed"):
            os.remove(p)
            return "removed the archive index we created"
    try:
        obj = read_json_file(p)
    except Exception:
        return "archive index changed since and is unreadable; left alone"
    obj["archived"] = [x for x in (obj.get("archived") or []) if x not in rec["idsAdded"]]
    write_file_atomic(p, json_compact(obj))
    return "removed our entries from the archive index (it had changed since)"


# ---------------------------------------------------------------------------
# Sidebar groups (opt-in --groups), in claude_desktop_config.json
# ---------------------------------------------------------------------------

def _ep(cfg):
    prefs = cfg.get("preferences") if isinstance(cfg, dict) else None
    ep = prefs.get("epitaxyPrefs") if isinstance(prefs, dict) else None
    return ep if isinstance(ep, dict) else None


def merge_groups(cfg, src_key, dst_key, session_ids):
    rec = {"srcKey": src_key, "dstKey": dst_key, "createdSectionsScope": False, "addedSectionIds": [],
           "createdGroupScope": False, "addedGroupIds": [], "addedAssignmentKeys": [], "addedOrderKeys": [],
           "addedNames": []}
    ep = _ep(cfg)
    if not ep:
        return rec
    names = []
    cs = ep.get("dframe-code-sections")
    src_cs = cs.get(src_key) if isinstance(cs, dict) else None
    if src_cs:
        src_manual = [s for s in (src_cs.get("sections") or []) if isinstance(s, dict) and s.get("kind") == "manual"]
        dst_cs = cs.get(dst_key)
        if not dst_cs:
            cs[dst_key] = json.loads(json.dumps(src_cs))
            rec["createdSectionsScope"] = True
            rec["addedSectionIds"] = [str(s.get("id")) for s in src_manual]
            names += [str(s.get("name")) for s in src_manual]
        else:
            secs = [s for s in (dst_cs.get("sections") or []) if s]
            existing = [str(s.get("id")) for s in secs]
            max_order = max([int(s["order"]) for s in secs if s.get("order") is not None] or [-1])
            added = []
            for s in src_manual:
                if str(s.get("id")) in existing:
                    continue
                c = json.loads(json.dumps(s))
                max_order += 1
                c["order"] = max_order
                secs.append(c)
                added.append(str(s.get("id")))
                names.append(str(s.get("name")))
            if added:
                dst_cs["sections"] = secs
            rec["addedSectionIds"] = added
    gs = ep.get("dframe-group-scopes")
    src_gs = gs.get(src_key) if isinstance(gs, dict) else None
    if src_gs:
        dst_gs = gs.get(dst_key)
        if not dst_gs:
            dst_gs = {"groups": [], "assignments": {}, "order": {}}
            gs[dst_key] = dst_gs
            rec["createdGroupScope"] = True
        dst_gs.setdefault("groups", [])
        if not dst_gs.get("assignments"):
            dst_gs["assignments"] = {}
        if not dst_gs.get("order"):
            dst_gs["order"] = {}
        existing = [str(g.get("id")) for g in dst_gs["groups"] if g]
        added_g = []
        for g in src_gs.get("groups") or []:
            if not g or str(g.get("id")) in existing:
                continue
            dst_gs["groups"].append(json.loads(json.dumps(g)))
            added_g.append(str(g.get("id")))
            if str(g.get("name")) not in names:
                names.append(str(g.get("name")))
        rec["addedGroupIds"] = added_g
        src_a, dst_a = src_gs.get("assignments") or {}, dst_gs["assignments"]
        for sid in session_ids:
            key = "code:" + sid
            if key in src_a and key not in dst_a:
                dst_a[key] = src_a[key]
                rec["addedAssignmentKeys"].append(key)
        src_o, dst_o = src_gs.get("order") or {}, dst_gs["order"]
        for gid in added_g:
            if gid in src_o and gid not in dst_o:
                dst_o[gid] = list(src_o[gid])
                rec["addedOrderKeys"].append(gid)
    rec["addedNames"] = [n for n in names if n]
    return rec


def undo_groups(cfg, rec):
    ep = _ep(cfg)
    if not ep:
        return
    k = rec["dstKey"]
    cs = ep.get("dframe-code-sections")
    if isinstance(cs, dict):
        if rec.get("createdSectionsScope"):
            cs.pop(k, None)
        elif rec.get("addedSectionIds") and isinstance(cs.get(k), dict):
            cs[k]["sections"] = [s for s in (cs[k].get("sections") or []) if s and str(s.get("id")) not in rec["addedSectionIds"]]
    gs = ep.get("dframe-group-scopes")
    if isinstance(gs, dict):
        if rec.get("createdGroupScope"):
            gs.pop(k, None)
        elif isinstance(gs.get(k), dict):
            d = gs[k]
            if rec.get("addedGroupIds"):
                d["groups"] = [g for g in (d.get("groups") or []) if g and str(g.get("id")) not in rec["addedGroupIds"]]
            for key in rec.get("addedAssignmentKeys") or []:
                (d.get("assignments") or {}).pop(key, None)
            for key in rec.get("addedOrderKeys") or []:
                (d.get("order") or {}).pop(key, None)


def read_config(p):
    try:
        return read_json_file(p) if os.path.exists(p) else None
    except Exception:
        return None


def write_config(p, cfg):
    write_file_atomic(p, json.dumps(cfg, indent=2, ensure_ascii=False))


# ---------------------------------------------------------------------------
# list
# ---------------------------------------------------------------------------

def org_info(org):
    cards = cards_in(org["path"])
    ok = [c for c in cards if c["ok"]]
    last = os.path.getmtime(org["path"])
    for n in os.listdir(org["path"]):
        fp = os.path.join(org["path"], n)
        if os.path.isfile(fp):
            last = max(last, os.path.getmtime(fp))
    samples = [format_title(c["title"], 50) for c in sorted((c for c in ok if not c["archived"]), key=lambda c: c["activity"], reverse=True)[:3]]
    return {"org": org, "total": len(ok), "archived": sum(1 for c in ok if c["archived"]),
            "unreadable": len(cards) - len(ok), "newest": max([c["activity"] for c in ok] or [0]),
            "last_changed": last, "samples": samples}


def cmd_list(opts):
    roots = app_roots(opts)
    if not roots:
        fail("Could not find Claude's data folder on this computer.\n"
             "Make sure the Claude desktop app is installed and that you have opened the Code tab at least once.")
    infos = [org_info(o) for o in org_folders(roots)]
    current = max(infos, key=lambda i: i["last_changed"]) if infos else None
    say("Claude Code-tab session folders on this computer")
    say("(Unofficial tool. Nothing is changed by 'list'.)")
    for root in roots:
        say()
        say("Claude data folder: %s" % root)
        here = [i for i in infos if i["org"]["root"] == root]
        if not here:
            say("  (no account folders yet)")
        accts = []
        for i in here:
            if i["org"]["account"] not in accts:
                accts.append(i["org"]["account"])
        for acct in accts:
            say()
            say("  Account %s" % acct)
            for i in [i for i in here if i["org"]["account"] == acct]:
                mark = "   <-- likely current (changed most recently)" if i is current else ""
                say("    Org %s%s" % (i["org"]["org"], mark))
                extra = []
                if i["archived"]:
                    extra.append("%d archived" % i["archived"])
                if i["unreadable"]:
                    extra.append("%d unreadable" % i["unreadable"])
                say("      Sessions:        %d%s" % (i["total"], " (%s)" % ", ".join(extra) if extra else ""))
                say("      Newest activity: %s" % format_ms(i["newest"]))
                say("      Last changed:    %s" % _dt.datetime.fromtimestamp(i["last_changed"]).strftime("%Y-%m-%d %H:%M"))
                if i["samples"]:
                    say("      Recent titles:   " + ", ".join('"%s"' % s for s in i["samples"]))
                say("      Use it as:       %s/%s" % (i["org"]["account"][:8], i["org"]["org"][:8]))
        for e in empty_accounts(root):
            say()
            say("  Account %s" % e)
            say("    (no workspace folder yet: sign in with this account and open the Code tab once)")
    say()
    say("Cloud sessions (cloud icon in the sidebar) are kept by Anthropic, not on this computer, so they are not listed here.")
    say()
    say("Next step: preview a transfer (nothing is changed):")
    say("  python claude_session_transfer.py transfer --from <old account> --to <new account>")


# ---------------------------------------------------------------------------
# transfer
# ---------------------------------------------------------------------------

def transfer_plan(src, dst, opts, t_index):
    src_t = tombstones(src["path"])
    dst_t = tombstones(dst["path"]) if dst else set()
    only = opts.get("only")
    items, outside = [], 0
    for c in cards_in(src["path"]):
        reason = None
        if not c["ok"]:
            reason = "unreadable"
        elif only and not under_folder(c["cwd"], only) and not under_folder(c["origin_cwd"], only):
            outside += 1
            continue
        elif c["session_id"].lower() != ("local_" + c["uuid"]).lower():
            reason = "id-mismatch"
        elif c["archived"] and not opts.get("archived"):
            reason = "archived"
        elif c["uuid"].lower() in src_t or (c["cli"] and c["cli"].lower() in src_t):
            reason = "deleted-in-source"
        elif dst and os.path.exists(os.path.join(dst["path"], c["file_name"])):
            reason = "exists"
        elif c["uuid"].lower() in dst_t or (c["cli"] and c["cli"].lower() in dst_t):
            reason = "deleted-in-target"
        elif not c["cli"] or c["cli"].lower() not in t_index:
            reason = "no-transcript"
        items.append({"card": c, "action": "skip" if reason else "copy", "reason": reason})
    return {"items": items, "outside": outside}


def write_plan(plan, verb):
    copy = sorted((i for i in plan["items"] if i["action"] == "copy"), key=lambda i: i["card"]["activity"], reverse=True)
    skip = sorted((i for i in plan["items"] if i["action"] == "skip"), key=lambda i: i["card"]["activity"], reverse=True)
    say()
    say("%s (%d):" % (verb, len(copy)))
    if not copy:
        say("  (none)")
    for i in copy:
        c = i["card"]
        say("  + %s  %s%s   [%s]" % (format_ms(c["activity"]), format_title(c["title"]), " [archived]" if c["archived"] else "", c["cwd"]))
    say()
    say("Will skip (%d):" % len(skip))
    if not skip:
        say("  (none)")
    for i in skip:
        c = i["card"]
        label = format_title(c["title"]) if c["ok"] else c["file_name"]
        say("  - %s  -- %s" % (label, REASON_TEXT[i["reason"]]))
    if plan["outside"]:
        say()
        say("(%d other session(s) are outside the --only folder and were ignored.)" % plan["outside"])
    counts = {}
    for i in skip:
        counts[i["reason"]] = counts.get(i["reason"], 0) + 1
    say()
    s = "Summary: %d to copy, %d skipped" % (len(copy), len(skip))
    if counts:
        s += " (" + ", ".join("%d %s" % (counts[k], k) for k in sorted(counts)) + ")"
    say(s)
    missing = counts.get("no-transcript", 0)
    if missing:
        say("WARNING: %d session(s) have no conversation file on this computer, so they would open empty. They are skipped." % missing)
    return copy


def cmd_transfer(opts):
    roots = app_roots(opts)
    if not roots:
        fail("Could not find Claude's data folder on this computer.")
    orgs = org_folders(roots)
    src = resolve_org(opts.get("from"), orgs, "from")
    dst = resolve_org(opts.get("to"), orgs, "to")
    if src["path"] == dst["path"]:
        fail("--from and --to point to the same folder. Pick two different accounts.")
    keep = bool(opts.get("keep-account-fields"))
    apply = bool(opts.get("apply"))

    say("Transfer of Code-tab sessions")
    say("  From (old): %s" % src["key"])
    say("  To   (new): %s" % dst["key"])
    say("  Data folder: %s" % dst["root"])
    say("  Connector settings: " + ("copied exactly as they are (--keep-account-fields)" if keep
                                     else "reset in the copies, so the new account uses its own connectors"))
    if opts.get("only"):
        say("  Only sessions in folder: %s" % opts["only"])

    t_index = transcript_index()
    copy = write_plan(transfer_plan(src, dst, opts, t_index), "Will copy")

    cfg_path = os.path.join(dst["root"], "claude_desktop_config.json")
    preview = None
    if opts.get("groups"):
        say()
        if src["root"] != dst["root"]:
            say("Sidebar groups: skipped (the two accounts are in different Claude data folders).")
        else:
            cfg = read_config(cfg_path)
            if not cfg:
                say("Sidebar groups: skipped (couldn't read the app's settings file).")
            else:
                preview = merge_groups(cfg, src["key"], dst["key"], [i["card"]["session_id"] for i in copy])
                n = preview["addedNames"]
                if not n and not preview["addedAssignmentKeys"]:
                    say("Sidebar groups: nothing to add.")
                else:
                    say("Sidebar groups: would add %d group(s)%s and file %d session(s) into them."
                        % (len(n), (": " + ", ".join('"%s"' % format_title(x, 40) for x in n)) if n else "", len(preview["addedAssignmentKeys"])))
    say()
    say("Cloud sessions (cloud icon in the sidebar) are stored by Anthropic, not on this computer. They are not part of this transfer.")

    if not apply:
        say()
        say("DRY RUN: nothing was changed.")
        if copy:
            say("To do it for real: quit Claude completely (also from the tray), then run the same command with --apply added.")
        return

    assert_app_closed()
    if not copy and not (preview and (preview["addedNames"] or preview["addedAssignmentKeys"])):
        say()
        say("Nothing to copy. Nothing was changed.")
        return

    say()
    say("Making a backup first...")
    zp, nfiles = new_backup_zip([src, dst], "transfer")
    say("  Backup saved: %s (%d files)" % (zp, nfiles))
    run_dir = new_run_dir("transfer")
    m = new_manifest("transfer", dst)
    m["from"], m["backupZip"], m["keepAccountFields"] = src["key"], zp, keep
    save_manifest(run_dir, m)

    done = failed = 0
    archived_ids, copied_ids = [], []
    for i in copy:
        c = i["card"]
        target = os.path.join(dst["path"], c["file_name"])
        try:
            with open(c["file"], "rb") as f:
                data = card_bytes_for_target(f.read(), keep, None)
            write_new_file(target, data)
            m["addedFiles"].append({"path": target, "sha256": sha256_bytes(data)})
            copied_ids.append(c["session_id"])
            if c["archived"]:
                archived_ids.append(c["session_id"])
            done += 1
        except Exception as e:
            failed += 1
            say("  ! Could not copy '%s': %s" % (format_title(c["title"]), type(e).__name__))
        save_manifest(run_dir, m)

    if archived_ids:
        m["archivedIdx"] = update_archived_idx(dst["path"], archived_ids, run_dir)
        save_manifest(run_dir, m)

    if opts.get("groups") and src["root"] == dst["root"]:
        cfg = read_config(cfg_path)
        if cfg:
            rec = merge_groups(cfg, src["key"], dst["key"], copied_ids)
            if rec["addedSectionIds"] or rec["addedGroupIds"] or rec["addedAssignmentKeys"] or rec["createdSectionsScope"] or rec["createdGroupScope"]:
                # Keep the original bytes so undo can put the file back exactly.
                cfg_copy = os.path.join(run_dir, "claude_desktop_config.json.orig")
                shutil.copyfile(cfg_path, cfg_copy)
                m["configPath"], m["configBackup"], m["groups"] = cfg_path, cfg_copy, rec
                save_manifest(run_dir, m)
                write_config(cfg_path, cfg)
                m["configWrittenSha256"] = sha256_file(cfg_path)
                say("  Sidebar groups added: %d" % len(rec["addedNames"]))

    m["status"], m["finishedAt"] = "complete", now_iso()
    save_manifest(run_dir, m)
    say()
    say("Done. Copied %d session(s)." % done + (" %d could not be copied." % failed if failed else ""))
    say("Undo record: %s" % os.path.join(run_dir, "manifest.json"))
    say("Now open Claude, go to the Code tab, and check the sidebar.")
    say("If anything looks wrong, quit Claude and run:  python claude_session_transfer.py undo")


# ---------------------------------------------------------------------------
# backup
# ---------------------------------------------------------------------------

def cmd_backup(opts):
    roots = app_roots(opts)
    if not roots:
        fail("Could not find Claude's data folder on this computer.")
    orgs = org_folders(roots)
    pick = []
    if opts.get("from"):
        pick.append(resolve_org(opts["from"], orgs, "from"))
    if opts.get("to"):
        pick.append(resolve_org(opts["to"], orgs, "to"))
    label = "selected"
    if not pick:
        pick, label = orgs, "all"
    if not pick:
        fail("There are no session folders to back up.")
    zp, n = new_backup_zip(pick, label)
    say("Backup saved: %s" % zp)
    say("It contains %d file(s) from %d account/org folder(s). Your sign-in details are not included." % (n, len(pick)))


# ---------------------------------------------------------------------------
# undo
# ---------------------------------------------------------------------------

def inside(path, d):
    if not path or not d:
        return False
    p = os.path.abspath(path).lower().replace("/", "\\")
    dd = os.path.abspath(d).rstrip("\\/").lower().replace("/", "\\")
    return p.startswith(dd + "\\")


def latest_manifest():
    runs = os.path.join(tool_home(), "runs")
    for d in sorted(_subdirs(runs), reverse=True):
        mp = os.path.join(runs, d, "manifest.json")
        try:
            if not read_json_file(mp).get("undoneAt"):
                return mp
        except Exception:
            continue
    return None


def cmd_undo(opts):
    mp = opts.get("manifest") or latest_manifest()
    if not mp:
        fail("There is nothing to undo (no transfer or import record was found).")
    if not os.path.exists(mp):
        fail("Undo record not found: %s" % mp)
    m = read_json_file(mp)
    if m.get("tool") != TOOL_NAME:
        fail("That file is not an undo record from this tool: %s" % mp)
    if m.get("undoneAt"):
        fail("That %s was already undone on %s." % (m.get("kind"), m.get("undoneAt")))
    assert_app_closed()

    target = str(m.get("targetDir") or "")
    sess = os.path.dirname(os.path.dirname(target))
    if os.path.basename(sess) != "claude-code-sessions" or not inside(target, sess):
        fail("The undo record points somewhere unexpected. Nothing was changed.")
    projects = os.path.join(str(m.get("claudeHome") or ""), "projects")

    say("Undoing the %s from %s" % (m.get("kind"), m.get("createdAt")))
    removed = gone = refused = 0
    for f in m.get("addedFiles") or []:
        p = str(f.get("path") or "")
        if not (inside(p, target) or (m.get("kind") == "import" and inside(p, projects))):
            refused += 1
            continue
        if os.path.exists(p):
            os.remove(p)
            removed += 1
        else:
            gone += 1
    for d in sorted(m.get("createdDirs") or [], key=len, reverse=True):
        if not (inside(d, projects) or norm_path(d) == norm_path(projects)):
            continue
        if os.path.isdir(d) and not os.listdir(d):
            os.rmdir(d)
    say("  Removed %d file(s) that this tool had added." % removed)
    if gone:
        say("  %d file(s) were already gone." % gone)
    if refused:
        say("  %d entry(ies) pointed outside the expected folders and were left alone." % refused)
    if m.get("archivedIdx"):
        say("  Archive index: %s" % undo_archived_idx(m["archivedIdx"]))
    if m.get("groups") and m.get("configPath"):
        cp, bk, ws = m["configPath"], m.get("configBackup"), m.get("configWrittenSha256")
        cfg = None
        if bk and ws and os.path.exists(cp) and os.path.exists(bk) and sha256_file(cp) == ws:
            shutil.copyfile(bk, cp + ".cst-tmp")
            os.replace(cp + ".cst-tmp", cp)
            say("  Sidebar groups: restored the settings file exactly as it was.")
        elif (cfg := read_config(cp)) is not None:
            undo_groups(cfg, m["groups"])
            write_config(m["configPath"], cfg)
            say("  Sidebar groups: removed the groups and filings this tool had added.")
        else:
            say("  Sidebar groups: couldn't read the settings file; left alone.")
    m["undoneAt"] = now_iso()
    with open(mp, "w", encoding="utf-8", newline="") as f:
        json.dump(m, f, indent=2, ensure_ascii=False)
    say("Undo finished. Nothing else was touched.")


# ---------------------------------------------------------------------------
# export / import
# ---------------------------------------------------------------------------

def cmd_export(opts):
    roots = app_roots(opts)
    if not roots:
        fail("Could not find Claude's data folder on this computer.")
    src = resolve_org(opts.get("from"), org_folders(roots), "from")
    out = os.path.abspath(opts.get("out") or os.path.join(os.getcwd(), "claude-sessions-export-%s.zip" % stamp()))
    if os.path.exists(out):
        fail("The file '%s' already exists. Choose another name with --out." % out)
    t_index = transcript_index()
    say("Export of Code-tab sessions from %s" % src["key"])
    copy = write_plan(transfer_plan(src, None, opts, t_index), "Will export")
    if not copy:
        say()
        say("Nothing to export.")
        return
    sessions = []
    with zipfile.ZipFile(out, "x", zipfile.ZIP_DEFLATED) as z:
        for i in copy:
            c = i["card"]
            tpath = t_index[c["cli"].lower()]
            slug_dir = os.path.dirname(tpath)
            sl = os.path.basename(slug_dir)
            z.write(c["file"], "cards/" + c["file_name"])
            z.write(tpath, "transcripts/%s/%s.jsonl" % (sl, c["cli"]))
            side = os.path.join(slug_dir, c["cli"])
            if os.path.isdir(side):
                for dp, _, files in os.walk(side):
                    for n in sorted(files):
                        fp = os.path.join(dp, n)
                        z.write(fp, "transcripts/%s/%s" % (sl, os.path.relpath(fp, slug_dir).replace("\\", "/")))
            sessions.append({"sessionId": c["session_id"], "cliSessionId": c["cli"], "cwd": c["cwd"], "slug": sl, "isArchived": c["archived"]})
        meta = {"tool": TOOL_NAME, "version": VERSION, "kind": "export", "createdAt": now_iso(),
                "sourceUserHome": user_home(), "from": src["key"], "sessions": sessions}
        z.writestr("export.json", json.dumps(meta, indent=2, ensure_ascii=False))
    say()
    say("Export saved: %s" % out)
    say("This file contains your full conversations. Treat it like a private document.")
    say("On the other computer: sign in, open the Code tab once, quit Claude, then run the import command.")


def cmd_import(opts, raw_maps):
    fpath = opts.get("file")
    if not fpath:
        fail("Please give the export file with --file <path-to-zip>.")
    fpath = os.path.abspath(fpath)
    if not os.path.exists(fpath):
        fail("File not found: %s" % fpath)
    roots = app_roots(opts)
    if not roots:
        fail("Could not find Claude's data folder on this computer.")
    dst = resolve_org(opts.get("to"), org_folders(roots), "to")
    keep = bool(opts.get("keep-account-fields"))
    apply = bool(opts.get("apply"))
    maps = parse_maps(raw_maps)

    with zipfile.ZipFile(fpath, "r") as z:
        names = set(z.namelist())
        if "export.json" not in names:
            fail("This zip is not an export made by this tool (export.json is missing).")
        meta = json.loads(z.read("export.json").decode("utf-8-sig"))
        if meta.get("tool") != TOOL_NAME or meta.get("kind") != "export":
            fail("This zip is not an export made by this tool.")
        uh = user_home()
        src_home = meta.get("sourceUserHome")
        if src_home and norm_path(src_home) != norm_path(uh) and not any(norm_path(x["old"]) == norm_path(src_home) for x in maps):
            maps = sorted(maps + [{"old": src_home.rstrip("\\/"), "new": uh.rstrip("\\/")}], key=lambda x: len(x["old"]), reverse=True)
            say("Note: the export came from '%s'. Folders will be changed to '%s'. Use --map OLD=NEW to change this." % (src_home, uh))

        projects = os.path.join(claude_home(), "projects")
        t_index = transcript_index()
        dst_t = tombstones(dst["path"])
        items = []
        for s in meta.get("sessions") or []:
            sid, cli, sl = str(s.get("sessionId") or ""), str(s.get("cliSessionId") or ""), str(s.get("slug") or "")
            uid = sid[len("local_"):] if sid.startswith("local_") else ""
            new_cwd = map_path(str(s.get("cwd") or ""), maps)
            new_slug = slug(new_cwd) if sl == slug(str(s.get("cwd") or "")) else sl
            reason = None
            if not sid.startswith("local_") or not UUID_RE.match(uid) or not UUID_RE.match(cli) or not re.match(r"^[A-Za-z0-9._-]+$", sl):
                reason = "bad-entry"
            elif "cards/%s.json" % sid not in names:
                reason = "bad-entry"
            elif s.get("isArchived") and not opts.get("archived"):
                reason = "archived"
            elif opts.get("only") and not under_folder(new_cwd, opts["only"]):
                continue
            elif os.path.exists(os.path.join(dst["path"], sid + ".json")):
                reason = "exists"
            elif uid.lower() in dst_t or cli.lower() in dst_t:
                reason = "deleted-in-target"
            items.append({"s": s, "sid": sid, "cli": cli, "new_cwd": new_cwd, "new_slug": new_slug,
                          "reason": reason, "have_t": cli.lower() in t_index})
        copy = [i for i in items if not i["reason"]]
        skip = [i for i in items if i["reason"]]
        say("Import of Code-tab sessions into %s" % dst["key"])
        say()
        say("Will import (%d):" % len(copy))
        for i in copy:
            note = ""
            if i["have_t"]:
                note = " (conversation already on this computer; kept as is)"
            elif not os.path.exists(i["new_cwd"]):
                note = " (folder not found on this computer)"
            say("  + %s  [%s]%s" % (i["new_cwd"], i["sid"], note))
        say()
        say("Will skip (%d):" % len(skip))
        for i in skip:
            say("  - %s  -- %s" % (i["sid"], REASON_TEXT[i["reason"]]))
        if not apply:
            say()
            say("DRY RUN: nothing was changed. Quit Claude completely, then run the same command with --apply added.")
            return
        assert_app_closed()
        if not copy:
            say()
            say("Nothing to import. Nothing was changed.")
            return

        say()
        say("Making a backup first...")
        zp, _ = new_backup_zip([dst], "import")
        say("  Backup saved: %s" % zp)
        run_dir = new_run_dir("import")
        m = new_manifest("import", dst)
        m["from"], m["backupZip"], m["keepAccountFields"] = "file:" + fpath, zp, keep
        save_manifest(run_dir, m)
        done = 0
        archived_ids = []
        for i in copy:
            try:
                if not i["have_t"]:
                    tdir = os.path.join(projects, i["new_slug"])
                    for d in (projects, tdir):
                        if not os.path.isdir(d):
                            os.mkdir(d)
                            m["createdDirs"].append(d)
                    prefix = "transcripts/%s/" % i["s"]["slug"]
                    for en in sorted(names):
                        if not en.startswith(prefix) or en.endswith("/"):
                            continue
                        rel = en[len(prefix):]
                        if not (rel == i["cli"] + ".jsonl" or rel.startswith(i["cli"] + "/")):
                            continue
                        segs = rel.split("/")
                        if any(x in ("", ".", "..") or ":" in x or "\\" in x for x in segs):
                            continue
                        dest = tdir
                        for sgm in segs[:-1]:
                            dest = os.path.join(dest, sgm)
                            if not os.path.isdir(dest):
                                os.mkdir(dest)
                                m["createdDirs"].append(dest)
                        dest = os.path.join(dest, segs[-1])
                        if os.path.exists(dest):
                            continue
                        data = z.read(en)
                        write_new_file(dest, data)
                        m["addedFiles"].append({"path": dest, "sha256": sha256_bytes(data)})
                data = card_bytes_for_target(z.read("cards/%s.json" % i["sid"]), keep, maps)
                target = os.path.join(dst["path"], i["sid"] + ".json")
                write_new_file(target, data)
                m["addedFiles"].append({"path": target, "sha256": sha256_bytes(data)})
                if i["s"].get("isArchived"):
                    archived_ids.append(i["sid"])
                done += 1
            except Exception as e:
                say("  ! Could not import %s: %s" % (i["sid"], type(e).__name__))
            save_manifest(run_dir, m)
        if archived_ids:
            m["archivedIdx"] = update_archived_idx(dst["path"], archived_ids, run_dir)
        m["status"], m["finishedAt"] = "complete", now_iso()
        save_manifest(run_dir, m)
        say()
        say("Done. Imported %d session(s)." % done)
        say("Undo record: %s" % os.path.join(run_dir, "manifest.json"))


# ---------------------------------------------------------------------------
# help / main
# ---------------------------------------------------------------------------

HELP = """claude-session-transfer %s  (UNOFFICIAL - not affiliated with Anthropic)

Moves Claude Desktop Code-tab sessions from one account to another on this computer.

Commands:
  list                          Show the accounts found, with session counts and recent titles.
  transfer --from OLD --to NEW  Preview copying sessions from OLD to NEW (changes nothing).
           --apply              ...really copy them (Claude must be fully closed). Makes a backup first.
           --archived           ...include archived sessions.
           --only FOLDER        ...only sessions from this project folder.
           --keep-account-fields ...copy connector settings as they are (default: reset them).
           --groups             ...also copy custom sidebar groups.
  backup [--from X] [--to Y]    Zip the session folders (all of them if none given).
  undo [--manifest FILE]        Remove exactly what the last transfer/import added.
  export --from OLD [--out F]   Save sessions and their conversations to a zip for another PC.
  import --file F --to NEW      Preview importing that zip (add --apply to do it).
         --map OLD=NEW          Change folder paths, e.g. --map C:\\Users\\alice=C:\\Users\\bob
  version                       Show the version.

OLD and NEW are account IDs from "list". The first 8 characters are enough.
If an account has several orgs, use ACCOUNT/ORG.""" % VERSION


def main(argv=None):
    try:
        sys.stdout.reconfigure(errors="replace")
    except Exception:
        pass
    try:
        a = parse_args(sys.argv[1:] if argv is None else argv)
        cmd, opts = a["command"], a["opts"]
        if not cmd or opts.get("help") or cmd == "help":
            say(HELP)
            return 0
        handlers = {"list": lambda: cmd_list(opts), "transfer": lambda: cmd_transfer(opts),
                    "backup": lambda: cmd_backup(opts), "undo": lambda: cmd_undo(opts),
                    "export": lambda: cmd_export(opts), "import": lambda: cmd_import(opts, a["map"]),
                    "version": lambda: say("%s %s" % (TOOL_NAME, VERSION))}
        if cmd not in handlers:
            fail("Unknown command '%s'. Run the 'help' command to see the commands." % cmd)
        handlers[cmd]()
        return 0
    except UserError as e:
        say()
        say("ERROR: %s" % e)
        return e.code
    except Exception as e:
        msg = str(e)
        if len(msg) > 200:
            msg = msg[:200] + "..."
        say()
        say("UNEXPECTED ERROR (%s): %s" % (type(e).__name__, msg))
        say("Please report this. If a transfer was running, run the undo command to remove what was added.")
        return 1


if __name__ == "__main__":
    sys.exit(main())

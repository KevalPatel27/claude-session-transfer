"""pytest suite for claude_session_transfer.py.

Runs only against temp copies of tests/fixtures (fake data). CST_TEST_MODE=1
makes the tool refuse to look at any real Claude folder.
Run:  python -m pytest tests
"""
import hashlib
import json
import os
import shutil
import sys

import pytest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, REPO)
import claude_session_transfer as cst  # noqa: E402

FIXTURES = os.path.join(REPO, "tests", "fixtures")
OLD_A, OLD_O = "aaaaaaaa-1111-4111-8111-111111111111", "bbbbbbbb-2222-4222-8222-222222222222"
NEW_A, NEW_O = "cccccccc-3333-4333-8333-333333333333", "dddddddd-4444-4444-8444-444444444444"
C1 = "local_10000001-0000-4000-8000-000000000001.json"
C4 = "local_10000004-0000-4000-8000-000000000004.json"
C6 = "local_10000006-0000-4000-8000-000000000006.json"


class Env:
    def __init__(self, root, capsys, monkeypatch):
        self.root, self.capsys, self.mp = root, capsys, monkeypatch
        self.src = os.path.join(root, "appdata", "claude-code-sessions", OLD_A, OLD_O)
        self.dst = os.path.join(root, "appdata", "claude-code-sessions", NEW_A, NEW_O)
        self.cfg = os.path.join(root, "appdata", "claude_desktop_config.json")
        self.claude_home = os.path.join(root, "claude-home")
        self.tool_home = os.path.join(root, "toolhome")

    def run(self, *args, procs=""):
        self.mp.setenv("CST_TEST_FAKE_PROCESSES", procs)
        self.capsys.readouterr()
        code = cst.main(list(args))
        return code, self.capsys.readouterr().out


@pytest.fixture
def env(tmp_path, capsys, monkeypatch):
    root = str(tmp_path / "w")
    shutil.copytree(FIXTURES, root)
    e = Env(root, capsys, monkeypatch)
    with open(os.path.join(e.src, "local_10000005-0000-4000-8000-000000000005.json"), "wb") as f:
        f.write(b"\0" * 128)  # corrupt card, like one seen on a real machine
    monkeypatch.setenv("CST_TEST_MODE", "1")
    monkeypatch.setenv("CST_APPDATA_ROOTS", os.path.join(root, "appdata"))
    monkeypatch.setenv("CST_CLAUDE_HOME", e.claude_home)
    monkeypatch.setenv("CST_HOME", e.tool_home)
    return e


def tree(d):
    out = []
    for dp, _, files in os.walk(d):
        for n in sorted(files):
            p = os.path.join(dp, n)
            with open(p, "rb") as f:
                out.append((os.path.relpath(p, d), hashlib.sha256(f.read()).hexdigest()))
    return sorted(out)


def load(p):
    with open(p, encoding="utf-8") as f:
        return json.load(f)


def test_list(env):
    code, out = env.run("list")
    assert code == 0
    assert "Account " + OLD_A in out and "Account " + NEW_A in out
    assert "Sessions:        6 (1 archived, 1 unreadable)" in out
    assert "likely current" in out
    assert "Fix login bug" in out
    assert "SECRET-CONTENT" not in out


def test_dry_run_changes_nothing(env):
    before = tree(env.root)
    code, out = env.run("transfer", "--from", "aaaaaaaa", "--to", "cccccccc")
    assert code == 0
    assert tree(env.root) == before
    assert "DRY RUN" in out and "Will copy (2)" in out
    assert "Already moved  -- already in the new account" in out
    assert "Old archived chat  -- archived" in out
    assert "Deleted in new  -- it was deleted in the new account" in out
    assert "damaged or unreadable" in out
    assert "Cloud sessions" in out
    assert "SECRET-CONTENT" not in out


def test_missing_transcript_warns_and_skips(env):
    code, out = env.run("transfer", "--from", "aaaaaaaa", "--to", "cccccccc", "--apply")
    assert code == 0
    assert "Lost transcript  -- conversation file not found" in out
    assert "WARNING: 1 session(s) have no conversation file" in out
    assert not os.path.exists(os.path.join(env.dst, "local_10000003-0000-4000-8000-000000000003.json"))


def test_apply_resets_account_fields_and_backs_up(env):
    existing = tree(env.dst)
    code, out = env.run("transfer", "--from", "aaaaaaaa", "--to", "cccccccc", "--apply")
    assert code == 0, out
    assert "Done. Copied 2 session(s)." in out
    c1 = load(os.path.join(env.dst, C1))
    assert c1["enabledMcpTools"] == {} and c1["remoteMcpServersConfig"] == [] and c1["connectorKeyHolders"] == {}
    assert "bridgeSessionIds" not in c1
    assert c1["title"] == "Fix login bug" and c1["envScopeId"] == "builtin_local"
    assert c1["promptAppendSnapshot"]["text"] == "SECRET-CONTENT-DO-NOT-PRINT"
    assert load(os.path.join(env.dst, C6))["title"] == "Caf\u00e9 \u2615 notes"
    assert dict(existing)[C4] == dict(tree(env.dst))[C4]
    assert len(os.listdir(os.path.join(env.tool_home, "backups"))) == 1
    assert "SECRET-CONTENT" not in out


def test_keep_account_fields_is_byte_identical(env):
    code, _ = env.run("transfer", "--from", "aaaaaaaa", "--to", "cccccccc", "--apply", "--keep-account-fields")
    assert code == 0
    with open(os.path.join(env.src, C1), "rb") as a, open(os.path.join(env.dst, C1), "rb") as b:
        assert a.read() == b.read()


def test_reset_output_matches_powershell_algorithm(env):
    # Only the three values change and one key is removed; everything else stays byte-identical.
    with open(os.path.join(env.src, C1), "rb") as f:
        raw = f.read()
    out = cst.card_bytes_for_target(raw, False, None).decode("utf-8")
    src = raw.decode("utf-8")
    assert out.startswith(src[: src.index('"enabledMcpTools"')])
    assert '"enabledMcpTools":{}' in out and '"remoteMcpServersConfig":[]' in out


def test_duplicates_skipped_on_second_run(env):
    env.run("transfer", "--from", "aaaaaaaa", "--to", "cccccccc", "--apply")
    state = tree(env.dst)
    code, out = env.run("transfer", "--from", "aaaaaaaa", "--to", "cccccccc", "--apply")
    assert code == 0
    assert "Will copy (0)" in out and "Nothing to copy. Nothing was changed." in out
    assert tree(env.dst) == state


def test_archived_updates_index(env):
    code, _ = env.run("transfer", "--from", "aaaaaaaa", "--to", "cccccccc", "--archived", "--apply")
    assert code == 0
    idx = load(os.path.join(env.dst, "archived-sessions.idx"))
    assert idx["v"] == 1 and "local_10000002-0000-4000-8000-000000000002" in idx["archived"]


def test_only_filters_by_folder(env):
    code, out = env.run("transfer", "--from", "aaaaaaaa", "--to", "cccccccc", "--only", "C:\\Work\\beta\\", "--apply")
    assert code == 0
    assert "Done. Copied 1 session(s)." in out
    assert os.path.exists(os.path.join(env.dst, C6)) and not os.path.exists(os.path.join(env.dst, C1))


def test_source_tombstone_respected(env):
    p = os.path.join(env.src, "local_10000009-0000-4000-8000-000000000009.json")
    with open(os.path.join(env.src, C1), encoding="utf-8") as f:
        t = f.read().replace("local_10000001-0000-4000-8000-000000000001", "local_10000009-0000-4000-8000-000000000009")
    with open(p, "w", encoding="utf-8") as f:
        f.write(t)
    with open(os.path.join(env.src, "deleted_10000009-0000-4000-8000-000000000009"), "w") as f:
        f.write("1")
    _, out = env.run("transfer", "--from", "aaaaaaaa", "--to", "cccccccc")
    assert "it was deleted in the old account" in out


def test_undo_removes_exactly_what_was_added(env):
    before, src_before = tree(env.dst), tree(env.src)
    env.run("transfer", "--from", "aaaaaaaa", "--to", "cccccccc", "--archived", "--apply")
    extra = os.path.join(env.dst, "local_10000099-0000-4000-8000-000000000099.json")
    with open(extra, "w") as f:
        f.write('{"sessionId":"local_10000099-0000-4000-8000-000000000099"}')
    code, out = env.run("undo")
    assert code == 0, out
    assert "Removed 3 file(s)" in out
    assert os.path.exists(extra)
    os.remove(extra)
    assert tree(env.dst) == before
    assert tree(env.src) == src_before
    code, out = env.run("undo")
    assert code == 1 and "nothing to undo" in out


def test_undo_restores_existing_index(env):
    p = os.path.join(env.dst, "archived-sessions.idx")
    with open(p, "w", newline="") as f:
        f.write('{"v":1,"archived":["local_10000004-0000-4000-8000-000000000004"]}')
    orig = tree(env.dst)
    env.run("transfer", "--from", "aaaaaaaa", "--to", "cccccccc", "--archived", "--apply")
    env.run("undo")
    assert tree(env.dst) == orig


@pytest.mark.parametrize("proc", [
    "C:\\Program Files\\WindowsApps\\Claude_1.0_x64__abc\\app\\Claude.exe",
    "/Applications/Claude.app/Contents/MacOS/Claude",
    "<unknown>",
])
def test_refuses_apply_while_app_running(env, proc):
    before = tree(env.root)
    code, out = env.run("transfer", "--from", "aaaaaaaa", "--to", "cccccccc", "--apply", procs=proc)
    assert code == 2
    assert "Claude desktop app is still running" in out
    assert tree(env.root) == before


def test_cli_alone_does_not_block(env):
    code, out = env.run("transfer", "--from", "aaaaaaaa", "--to", "cccccccc", "--apply",
                        procs="C:\\Users\\x\\AppData\\Local\\Claude-Data\\claude_x\\claude-code\\2.1\\h\\claude.exe;/Users/x/.local/share/claude/versions/2.1/claude")
    assert code == 0, out


def test_refuses_undo_and_import_while_app_running(env):
    env.run("transfer", "--from", "aaaaaaaa", "--to", "cccccccc", "--apply")
    assert env.run("undo", procs="<unknown>")[0] == 2
    z = os.path.join(env.root, "e.zip")
    env.run("export", "--from", "aaaaaaaa", "--out", z)
    assert env.run("import", "--file", z, "--to", "cccccccc", "--apply", procs="<unknown>")[0] == 2


def test_groups_copied_and_undone(env):
    before = load(env.cfg)
    with open(env.cfg, "rb") as f:
        raw_before = f.read()
    code, out = env.run("transfer", "--from", "aaaaaaaa", "--to", "cccccccc", "--groups", "--apply")
    assert code == 0, out
    k = NEW_A + "/" + NEW_O
    cfg = load(env.cfg)
    gs = cfg["preferences"]["epitaxyPrefs"]["dframe-group-scopes"][k]
    assert len(gs["groups"]) == 1
    assert gs["assignments"]["code:local_10000001-0000-4000-8000-000000000001"] == "cg-99999999-0000-4000-8000-000000000001"
    assert "cg-99999999-0000-4000-8000-000000000001" in [s["id"] for s in cfg["preferences"]["epitaxyPrefs"]["dframe-code-sections"][k]["sections"]]
    assert cfg["coworkUserFilesPath"] == before["coworkUserFilesPath"]
    with open(env.cfg, "rb") as f:
        assert f.read() != raw_before
    code, out = env.run("undo")
    assert "restored the settings file exactly" in out
    with open(env.cfg, "rb") as f:
        assert f.read() == raw_before


def test_groups_undo_fallback_keeps_later_app_changes(env):
    env.run("transfer", "--from", "aaaaaaaa", "--to", "cccccccc", "--groups", "--apply")
    cfg = load(env.cfg)
    cfg["preferences"]["sidebarMode"] = "changed-by-app"
    with open(env.cfg, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2)
    code, out = env.run("undo")
    assert "removed the groups and filings" in out
    cfg = load(env.cfg)
    k = NEW_A + "/" + NEW_O
    assert cfg["preferences"]["sidebarMode"] == "changed-by-app"
    assert k not in cfg["preferences"]["epitaxyPrefs"]["dframe-group-scopes"]
    assert [s["id"] for s in cfg["preferences"]["epitaxyPrefs"]["dframe-code-sections"][k]["sections"]] == ["pinned", "sessions"]


def test_export_import_with_map(env):
    z = os.path.join(env.root, "export.zip")
    assert env.run("export", "--from", "aaaaaaaa", "--out", z)[0] == 0
    shutil.rmtree(os.path.join(env.claude_home, "projects"))
    code, out = env.run("import", "--file", z, "--to", "cccccccc", "--map", "C:\\Work=D:\\Jobs")
    assert "DRY RUN" in out and not os.path.exists(os.path.join(env.claude_home, "projects"))
    code, out = env.run("import", "--file", z, "--to", "cccccccc", "--map", "C:\\Work=D:\\Jobs", "--apply")
    assert code == 0, out
    pj = os.path.join(env.claude_home, "projects")
    assert os.path.exists(os.path.join(pj, "D--Jobs-beta", "20000006-0000-4000-8000-000000000006.jsonl"))
    assert os.path.exists(os.path.join(pj, "D--Jobs-beta", "20000006-0000-4000-8000-000000000006", "subagents", "agent-1.jsonl"))
    c6 = load(os.path.join(env.dst, C6))
    assert c6["cwd"] == "D:\\Jobs\\beta" and c6["folderPlace"]["realPath"] == "D:\\Jobs\\beta"
    assert c6["remoteMcpServersConfig"] == []
    assert env.run("undo")[0] == 0
    assert not os.path.exists(pj)


def test_several_workspaces_lists_ready_to_copy_choices(env):
    os.makedirs(os.path.join(env.root, "appdata", "claude-code-sessions", OLD_A, "eeeeeeee-5555-4555-8555-555555555555"))
    code, out = env.run("transfer", "--from", "aaaaaaaa", "--to", "cccccccc")
    assert code == 1
    assert "Account aaaaaaaa has more than one workspace on this computer. Pick one:" in out
    assert "  --from aaaaaaaa/bbbbbbbb    6 sessions, newest " in out
    assert "  --from aaaaaaaa/eeeeeeee    0 sessions" in out
    assert out.index("aaaaaaaa/bbbbbbbb") < out.index("aaaaaaaa/eeeeeeee")
    assert "in place of --from aaaaaaaa." in out
    assert env.run("transfer", "--from", "aaaaaaaa/bbbbbbbb", "--to", "cccccccc")[0] == 0


def test_unknown_account_message(env):
    code, out = env.run("transfer", "--from", "ffffffff", "--to", "cccccccc")
    assert code == 1 and "No account folder starts with 'ffffffff'" in out


def test_powershell_and_python_manifests_are_compatible(env):
    # Python undo must understand the same manifest keys the .ps1 writes.
    env.run("transfer", "--from", "aaaaaaaa", "--to", "cccccccc", "--apply")
    runs = os.path.join(env.tool_home, "runs")
    m = load(os.path.join(runs, os.listdir(runs)[0], "manifest.json"))
    for k in ("tool", "version", "kind", "status", "targetDir", "addedFiles", "archivedIdx", "groups", "undoneAt"):
        assert k in m


# ---- unit tests -----------------------------------------------------------

def test_edit_top_level_json():
    s = '{"a":1,"b":{"x":"}{,]["},"c":[1,{"d":"\\"q\\""}],"e":"keep \\\\ me","f":true}'
    assert cst.edit_top_level_json(s, {"b": "{}", "c": "[]"}, []) == '{"a":1,"b":{},"c":[],"e":"keep \\\\ me","f":true}'
    assert cst.edit_top_level_json(s, {}, ["a"]) == '{"b":{"x":"}{,]["},"c":[1,{"d":"\\"q\\""}],"e":"keep \\\\ me","f":true}'
    assert cst.edit_top_level_json(s, {}, ["c"]) == '{"a":1,"b":{"x":"}{,]["},"e":"keep \\\\ me","f":true}'
    assert cst.edit_top_level_json(s, {}, ["f"]) == '{"a":1,"b":{"x":"}{,]["},"c":[1,{"d":"\\"q\\""}],"e":"keep \\\\ me"}'
    assert cst.edit_top_level_json('{"only":5}', {}, ["only"]) == "{}"


def test_map_path():
    maps = cst.parse_maps(["C:\\Users\\alice=C:\\Users\\bob", "C:\\Users\\alice\\work=/Users/bob/work"])
    assert cst.map_path("c:\\users\\ALICE\\docs\\x", maps) == "C:\\Users\\bob\\docs\\x"
    assert cst.map_path("C:\\Users\\alice\\work\\proj", maps) == "/Users/bob/work/proj"
    assert cst.map_path("C:\\Users\\alicex\\a", maps) == "C:\\Users\\alicex\\a"


def test_process_classification():
    assert cst.is_desktop_app_path("C:\\Program Files\\WindowsApps\\Claude_6_x64__x\\app\\Claude.exe")
    assert cst.is_desktop_app_path("<unknown>")
    assert not cst.is_desktop_app_path("C:\\Users\\u\\AppData\\Local\\Claude-Data\\claude_x\\claude-code\\2.1\\h\\claude.exe")
    assert not cst.is_desktop_app_path("/Users/u/Library/Application Support/Claude/claude-code/2.1/claude")


def test_test_mode_never_falls_back_to_real_folders(monkeypatch):
    monkeypatch.setenv("CST_TEST_MODE", "1")
    monkeypatch.delenv("CST_APPDATA_ROOTS", raising=False)
    with pytest.raises(cst.UserError):
        cst.app_roots({})

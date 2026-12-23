#!/usr/bin/env python3
"""Tests for universal AGY overlay sync, audit Gate 5, doctor 5b, and leak checks."""

from __future__ import annotations

import json
import os
import pathlib
import stat
import subprocess
import tempfile
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
FED_DIR = REPO_ROOT / "federation"
BIN_DIR = FED_DIR / "bin"
SYNC_SH = BIN_DIR / "sync-federation.sh"
FED_BIN = BIN_DIR / "fed"
DOCTOR_SH = BIN_DIR / "doctor.sh"

# Build leak-check needles dynamically so this test file contains no literal hits.
HARD_FORBIDDEN_NEEDLES = [
    "-".join(["go", "decor"]),
    ".".join(["212", "111", ""]),
    ".".join(["93", "92", ""]),
    ".".join(["45", "133", ""]),
    "/".join(["personal", "finance"]),
    "/".join(["", "srv", "".join(["go", "decor"])]),
    "_".join(["cad", "cad"]),
    "@" + "Go" + "Dekor",
]
ALL_FORBIDDEN_NEEDLES = HARD_FORBIDDEN_NEEDLES + [
    "".join(["go", "decor"]),
    ".".join(["192", "168", ""]),
]


def write_text(path: pathlib.Path, content: str, executable: bool = False) -> pathlib.Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    if executable:
        path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    return path


def make_env(home: pathlib.Path, ws: pathlib.Path, overlay: pathlib.Path, role: str) -> dict[str, str]:
    env = os.environ.copy()
    env["HOME"] = str(home)
    env["EMPIRE_WORKSPACE"] = str(ws)
    env["EMPIRE_OVERLAY_DIR"] = str(overlay)
    env["EMPIRE_ROLE"] = role
    return env


def scaffold_base(root: pathlib.Path, with_agy: bool = False) -> tuple[pathlib.Path, pathlib.Path, pathlib.Path]:
    home = root / "home"
    ws = root / "workspace"
    overlay = root / "overlay"
    home.mkdir(parents=True)
    overlay.mkdir(parents=True)
    for layer in ("platform", "factories", "domains", "projects", "personal"):
        (ws / layer).mkdir(parents=True)

    proj = ws / "domains" / "acme"
    write_text(proj / "AGENTS.md", "# acme\n")
    write_text(proj / ".agents" / "rules" / "00-federation-agents.md", "# bridge\n")

    manifest = {
        "groups": {
            "domains": {
                "acme": {"path": "domains/acme", "title": "Acme Demo"},
            }
        }
    }
    write_text(overlay / "workspace-manifest.json", json.dumps(manifest, indent=2) + "\n")
    write_text(overlay / "GLOBAL_AGENTS.md", "# Global\n")
    skill_dir = overlay / "skills" / "e-demo-check"
    write_text(skill_dir / "SKILL.md", "---\nname: e-demo-check\ndescription: demo\n---\n\n# Demo\n")

    if with_agy:
        agy_dir = overlay / "agy"
        hook_script = write_text(agy_dir / "scripts" / "demo_guard.py", "#!/usr/bin/env python3\nprint('ok')\n", executable=True)
        policy = {
            "hookRoles": {"demo-guard": ["client", "center"]},
            "pluginRoles": {"demo-readonly": ["center"]},
        }
        write_text(agy_dir / "policy.json", json.dumps(policy, indent=2) + "\n")
        hooks = {
            "demo-guard": {
                "enabled": True,
                "command": f"python3 {hook_script}",
            }
        }
        write_text(agy_dir / "hooks.json", json.dumps(hooks, indent=2) + "\n")

        pdir = agy_dir / "plugins" / "demo-readonly"
        write_text(pdir / "plugin.json", json.dumps({"name": "demo-readonly", "version": "0.1.0"}) + "\n")
        write_text(
            pdir / "agents" / "reviewer.md",
            "---\n"
            "name: reviewer\n"
            "description: Read-only demo reviewer\n"
            "subagent: true\n"
            "mainAgent: false\n"
            "tools:\n"
            "  - read_file\n"
            "  - search_web\n"
            "---\n\n"
            "Body.\n",
        )
    return home, ws, overlay


class FederationAgyTests(unittest.TestCase):
    def test_sync_without_agy_overlay_is_noop(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home, ws, overlay = scaffold_base(pathlib.Path(tmp), with_agy=False)
            res = subprocess.run([str(SYNC_SH)], env=make_env(home, ws, overlay, "center"), capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            self.assertFalse((home / ".config" / "empire" / "agy").exists())
            self.assertFalse((home / ".gemini" / "config" / "hooks.json").exists())
            self.assertFalse((home / ".gemini" / "config" / "config.json").exists())

    def test_sync_merges_hooks_preserves_foreign_and_leaves_config_untouched(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home, ws, overlay = scaffold_base(pathlib.Path(tmp), with_agy=True)
            gemini_cfg = home / ".gemini" / "config"
            config_json = write_text(gemini_cfg / "config.json", '{"keep":"sentinel-value"}\n')
            hooks_dst = write_text(
                gemini_cfg / "hooks.json",
                json.dumps({"custom-user-hook": {"enabled": False, "command": "/bin/true"}}, indent=2) + "\n",
            )
            hooks_dst.chmod(0o640)
            orig_config = config_json.read_text(encoding="utf-8")

            env = make_env(home, ws, overlay, "center")
            res = subprocess.run([str(SYNC_SH)], env=env, capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)

            merged = json.loads(hooks_dst.read_text(encoding="utf-8"))
            self.assertIn("custom-user-hook", merged)
            self.assertIn("demo-guard", merged)
            self.assertEqual(stat.S_IMODE(hooks_dst.stat().st_mode), 0o640)
            self.assertEqual(config_json.read_text(encoding="utf-8"), orig_config)
            self.assertTrue((home / ".config" / "empire" / "agy").is_symlink())

            chk_ok = subprocess.run([str(SYNC_SH), "--check"], env=env, capture_output=True, text=True)
            self.assertEqual(chk_ok.returncode, 0, chk_ok.stderr + chk_ok.stdout)

            # Introduce drift in managed key
            merged["demo-guard"]["enabled"] = False
            hooks_dst.write_text(json.dumps(merged, indent=2) + "\n", encoding="utf-8")
            chk_fail = subprocess.run([str(SYNC_SH), "--check"], env=env, capture_output=True, text=True)
            self.assertEqual(chk_fail.returncode, 1)

    def test_sync_refuses_corrupted_hooks_json(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home, ws, overlay = scaffold_base(pathlib.Path(tmp), with_agy=True)
            hooks_dst = write_text(home / ".gemini" / "config" / "hooks.json", "{broken json")
            res = subprocess.run([str(SYNC_SH)], env=make_env(home, ws, overlay, "client"), capture_output=True, text=True)
            self.assertEqual(res.returncode, 1)
            self.assertEqual(hooks_dst.read_text(encoding="utf-8"), "{broken json")

    def test_sync_role_filtering_center_vs_client(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home, ws, overlay = scaffold_base(pathlib.Path(tmp), with_agy=True)
            # First sync as center -> installs demo-readonly plugin and demo-guard hook
            res_center = subprocess.run([str(SYNC_SH)], env=make_env(home, ws, overlay, "center"), capture_output=True, text=True)
            self.assertEqual(res_center.returncode, 0, res_center.stderr + res_center.stdout)
            plugin_link = home / ".gemini" / "config" / "plugins" / "demo-readonly"
            self.assertTrue(plugin_link.is_symlink())

            # Check as client fails while center symlink remains
            chk_client = subprocess.run([str(SYNC_SH), "--check"], env=make_env(home, ws, overlay, "client"), capture_output=True, text=True)
            self.assertEqual(chk_client.returncode, 1)

            # Sync as client removes role-excluded overlay symlink and keeps demo-guard hook
            res_client = subprocess.run([str(SYNC_SH)], env=make_env(home, ws, overlay, "client"), capture_output=True, text=True)
            self.assertEqual(res_client.returncode, 0, res_client.stderr + res_client.stdout)
            self.assertFalse(plugin_link.exists())
            hooks_data = json.loads((home / ".gemini" / "config" / "hooks.json").read_text(encoding="utf-8"))
            self.assertIn("demo-guard", hooks_data)

    def test_sync_refuses_plugin_ownership_conflicts(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home, ws, overlay = scaffold_base(pathlib.Path(tmp), with_agy=True)
            plugin_dst = home / ".gemini" / "config" / "plugins" / "demo-readonly"
            plugin_dst.mkdir(parents=True)
            write_text(plugin_dst / "plugin.json", '{"name":"demo-readonly"}\n')
            res_dir = subprocess.run([str(SYNC_SH)], env=make_env(home, ws, overlay, "center"), capture_output=True, text=True)
            self.assertEqual(res_dir.returncode, 1)
            self.assertTrue(plugin_dst.is_dir() and not plugin_dst.is_symlink())

        with tempfile.TemporaryDirectory() as tmp:
            home, ws, overlay = scaffold_base(pathlib.Path(tmp), with_agy=True)
            foreign = pathlib.Path(tmp) / "marketplace-demo"
            foreign.mkdir(parents=True)
            plugin_dst = home / ".gemini" / "config" / "plugins" / "demo-readonly"
            plugin_dst.parent.mkdir(parents=True)
            plugin_dst.symlink_to(foreign)
            res_sym = subprocess.run([str(SYNC_SH)], env=make_env(home, ws, overlay, "center"), capture_output=True, text=True)
            self.assertEqual(res_sym.returncode, 1)
            self.assertEqual(os.path.realpath(plugin_dst), os.path.realpath(foreign))

    def test_fed_audit_gate5_valid_and_failures(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home, ws, overlay = scaffold_base(pathlib.Path(tmp), with_agy=True)
            env = make_env(home, ws, overlay, "center")
            self.assertEqual(subprocess.run([str(SYNC_SH)], env=env, capture_output=True, text=True).returncode, 0)

            # Valid baseline
            res_ok = subprocess.run([str(FED_BIN), "audit"], env=env, capture_output=True, text=True)
            self.assertEqual(res_ok.returncode, 0, res_ok.stdout + res_ok.stderr)
            self.assertIn("UNKNOWN", res_ok.stdout)

            # Non-executable hook script
            script = overlay / "agy" / "scripts" / "demo_guard.py"
            script.chmod(0o644)
            res_noexec = subprocess.run([str(FED_BIN), "audit"], env=env, capture_output=True, text=True)
            self.assertEqual(res_noexec.returncode, 1)
            self.assertIn("not executable", res_noexec.stdout)
            script.chmod(0o755)

            # Invalid hooks.json
            hooks_dst = home / ".gemini" / "config" / "hooks.json"
            good_hooks = hooks_dst.read_text(encoding="utf-8")
            hooks_dst.write_text("{bad", encoding="utf-8")
            res_badjson = subprocess.run([str(FED_BIN), "audit"], env=env, capture_output=True, text=True)
            self.assertEqual(res_badjson.returncode, 1)
            hooks_dst.write_text(good_hooks, encoding="utf-8")

            # Agent frontmatter failures: missing tools, mainAgent true, forbidden tool
            agent_md = overlay / "agy" / "plugins" / "demo-readonly" / "agents" / "reviewer.md"
            for label, body in [
                ("missing-tools", "---\nname: reviewer\ndescription: d\nsubagent: true\nmainAgent: false\n---\n"),
                ("main-agent-true", "---\nname: reviewer\ndescription: d\nsubagent: true\nmainAgent: true\ntools: [read_file]\n---\n"),
                ("forbidden-tool", "---\nname: reviewer\ndescription: d\nsubagent: true\nmainAgent: false\ntools: [read_file, mcp_send]\n---\n"),
            ]:
                agent_md.write_text(body, encoding="utf-8")
                res_bad = subprocess.run([str(FED_BIN), "audit"], env=env, capture_output=True, text=True)
                self.assertEqual(res_bad.returncode, 1, f"expected fail for {label}: {res_bad.stdout}")

    def test_fed_audit_orphan_mcp_warn_without_secret_leak(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home, ws, overlay = scaffold_base(pathlib.Path(tmp), with_agy=False)
            env = make_env(home, ws, overlay, "center")
            self.assertEqual(subprocess.run([str(SYNC_SH)], env=env, capture_output=True, text=True).returncode, 0)

            secret_url = "https://example.invalid/mcp?token=TOP_SECRET_999"
            secret_hdr = "Bearer SUPER_PRIVATE_KEY_888"
            write_text(
                home / ".gemini" / "config" / "mcp_config.json",
                json.dumps(
                    {
                        "mcpServers": {
                            "demo-srv": {
                                "serverUrl": secret_url,
                                "headers": {"Authorization": secret_hdr},
                            }
                        }
                    },
                    indent=2,
                )
                + "\n",
            )
            orphan_dir = home / ".gemini" / "antigravity" / "mcp" / "orphan_tool_cache"
            write_text(orphan_dir / "a.json", "{}\n")
            write_text(orphan_dir / "b.json", "{}\n")

            res = subprocess.run([str(FED_BIN), "audit"], env=env, capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn("[WARN]", res.stdout)
            self.assertIn("orphan_tool_cache", res.stdout)
            self.assertIn("2 file(s)", res.stdout)
            combined = res.stdout + res.stderr
            self.assertNotIn("TOP_SECRET_999", combined)
            self.assertNotIn("SUPER_PRIVATE_KEY_888", combined)
            self.assertNotIn(secret_url, combined)

    def test_doctor_section_5b_no_secret_or_command_leak(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home, ws, overlay = scaffold_base(pathlib.Path(tmp), with_agy=True)
            env = make_env(home, ws, overlay, "client")
            self.assertEqual(subprocess.run([str(SYNC_SH)], env=env, capture_output=True, text=True).returncode, 0)

            # Create one local/marketplace plugin
            local_p = home / ".gemini" / "config" / "plugins" / "local-ext"
            write_text(local_p / "plugin.json", '{"name":"local-ext"}\n')
            # Add an orphan MCP cache dir and secret in mcp_config.json
            write_text(
                home / ".gemini" / "config" / "mcp_config.json",
                json.dumps(
                    {
                        "mcpServers": {
                            "demo-srv": {
                                "serverUrl": "https://example.invalid/s?k=LEAK_URL_TOKEN",
                                "headers": {"Authorization": "Bearer LEAK_HDR_TOKEN"},
                            }
                        }
                    }
                )
                + "\n",
            )
            orphan_dir = home / ".gemini" / "antigravity" / "mcp" / "orphan-mcp"
            write_text(orphan_dir / "schema.json", "{}\n")

            # Also add a secret-looking command arg inside hooks.json
            hooks_dst = home / ".gemini" / "config" / "hooks.json"
            hdata = json.loads(hooks_dst.read_text(encoding="utf-8"))
            hdata["custom-user-hook"] = {"enabled": False, "command": "/bin/echo DO_NOT_PRINT_CMD"}
            hooks_dst.write_text(json.dumps(hdata, indent=2) + "\n", encoding="utf-8")

            res = subprocess.run([str(DOCTOR_SH)], env=env, capture_output=True, text=True)
            out = res.stdout + res.stderr
            self.assertIn("AGY plugins (1): local-ext(local/marketplace)", out)
            self.assertIn("demo-guard:enabled", out)
            self.assertIn("custom-user-hook:disabled", out)
            self.assertIn("orphan-mcp (1 file(s))", out)
            self.assertIn("UNKNOWN", out)
            self.assertNotIn("LEAK_URL_TOKEN", out)
            self.assertNotIn("LEAK_HDR_TOKEN", out)
            self.assertNotIn("DO_NOT_PRINT_CMD", out)

    def test_public_repo_leak_check(self) -> None:
        # Tests and templates must be 100% clean of all forbidden needles.
        for subdir in (FED_DIR / "tests", FED_DIR / "templates"):
            if not subdir.is_dir():
                continue
            for path in sorted(subdir.rglob("*")):
                if not path.is_file() or "__pycache__" in path.parts:
                    continue
                low = path.read_text(encoding="utf-8", errors="ignore").lower()
                for needle in ALL_FORBIDDEN_NEEDLES:
                    self.assertNotIn(needle.lower(), low, f"leak '{needle}' found in {path}")

        # Bin files must have zero hard secret/domain leaks.
        for path in sorted(BIN_DIR.iterdir()):
            if not path.is_file():
                continue
            low = path.read_text(encoding="utf-8", errors="ignore").lower()
            for needle in HARD_FORBIDDEN_NEEDLES:
                self.assertNotIn(needle.lower(), low, f"hard leak '{needle}' found in {path}")

        # Newly added AGY/MCP sections in bin files must have zero leaks of any kind.
        markers = [
            (SYNC_SH, "# 4c. Optional AGY overlay sync", "# end 4c AGY overlay sync"),
            (FED_BIN, "# Gate 5 (AGY overlay & orphan MCP cache", "# end Gate 5 AGY & MCP cache"),
            (DOCTOR_SH, "# 5b. AGY plugins, hooks & MCP tool cache", "# end 5b AGY plugins, hooks & MCP tool cache"),
        ]
        for path, start_m, end_m in markers:
            text = path.read_text(encoding="utf-8")
            s_idx = text.find(start_m)
            e_idx = text.find(end_m)
            self.assertNotEqual(s_idx, -1, f"start marker missing in {path}")
            self.assertNotEqual(e_idx, -1, f"end marker missing in {path}")
            block = text[s_idx:e_idx].lower()
            for needle in ALL_FORBIDDEN_NEEDLES:
                self.assertNotIn(needle.lower(), block, f"leak '{needle}' in new section of {path}")


if __name__ == "__main__":
    unittest.main()

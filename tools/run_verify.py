#!/usr/bin/env python3
"""End-to-end verification orchestrator for the rider cross-platform transfer
controller.

Runs, from the repository root:
  1. Icarus compile of the product RTL + self-checking scenario TB + fixture ROM
  2. seven self-checking scenarios (trace replay, happy/settle, clock skew and
     order rewrite, overlap arbitration, power-loss generation binding, HF
     throughput/in-flight measurement)
  3. the stock fixture replays (sh run.sh replay normal|boundary)
  4. the documented product synthesis entry (sh run.sh synth ...) with the
     latch assertion and netlist JSON check
  5. writes build/metrics.json and build/VERIFY_REPORT.md

Stdlib only.  Invoked as `python3 -I tools/run_verify.py [--skip-synth]`.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import time
from datetime import datetime, timezone

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BUILD = os.path.join(ROOT, "build")
SIMDIR = os.path.join(BUILD, "sim")

RTL_FILES = [
    "rtl/biz_timebase.v",
    "rtl/hold_table.v",
    "rtl/xfer_table.v",
    "rtl/xfer_guard_top.v",
]
TB_FILES = RTL_FILES + ["fixture/trace_rom.v", "sim/tb_xfer_guard.v"]

SCENARIOS = [
    (1, "trace_normal",   "Replay samples/normal.hex through the product"),
    (2, "trace_boundary", "Replay samples/boundary.hex (revoke/2nd gen/close/query)"),
    (3, "happy",          "Accept/confirm boundary, routing, partial+full settlement"),
    (4, "skew",           "Slow inbound clock immutability + confirm-before-accept"),
    (5, "overlap",        "Overlap hold + explicit owner decision + dedup/reorder"),
    (6, "pwr",            "Reset + context reload; late msgs bind original generation"),
    (7, "hf",             "High-frequency single input: throughput + max in-flight"),
]

METRIC_RE = re.compile(r"METRIC\s+(.+)")
KV_RE = re.compile(r"(\w+)=(-?\d+)")
RESULT_RE = re.compile(r"SCENARIO_ID=(\d+)\s+RESULT\s+(PASS|FAIL)")
FAIL_RE = re.compile(r"CHECK FAIL")


def log(msg):
    print(f"[verify] {msg}", flush=True)


def run_cmd(cmd, log_path=None, timeout=600, env=None):
    """Run a command, optionally teeing stdout/stderr to log_path."""
    t0 = time.time()
    proc = subprocess.run(
        cmd, cwd=ROOT, env=env,
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        timeout=timeout,
    )
    out = proc.stdout.decode("utf-8", errors="replace")
    dt = time.time() - t0
    if log_path:
        os.makedirs(os.path.dirname(log_path), exist_ok=True)
        with open(log_path, "w", encoding="utf-8") as f:
            f.write(out)
    return proc.returncode, out, dt


def tool_version(name, args):
    try:
        p = subprocess.run([name] + args, cwd=ROOT,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          timeout=30)
        return p.stdout.decode("utf-8", errors="replace").strip().splitlines()[0]
    except Exception as exc:  # pragma: no cover
        return f"unavailable ({exc})"


def main():
    skip_synth = "--skip-synth" in sys.argv
    os.makedirs(SIMDIR, exist_ok=True)
    summary = {"started_utc": datetime.now(timezone.utc).isoformat(),
               "root": ROOT, "steps": [], "scenarios": [], "metrics": {}}
    overall_ok = True

    # ---- toolchain -------------------------------------------------------
    tools = {
        "iverilog": tool_version("iverilog", ["-V"]),
        "vvp": tool_version("vvp", ["-V"]),
        "yosys": tool_version("yosys", ["--version"]),
        "sh": tool_version("sh", ["-c", "echo POSIX sh"]),
    }
    summary["tools"] = tools
    log("toolchain: " + "; ".join(f"{k}={v}" for k, v in tools.items()))
    for exe in ("iverilog", "vvp", "yosys", "sh"):
        if shutil.which(exe) is None:
            log(f"FATAL: required tool '{exe}' not found on PATH")
            return 2

    # ---- 1. compile ------------------------------------------------------
    compile_cmd = ["iverilog", "-g2005", "-Wall", "-o",
                   os.path.join("build", "tb_xfer.vvp")] + TB_FILES
    rc, out, dt = run_cmd(compile_cmd, os.path.join(SIMDIR, "compile.log"), 180)
    summary["steps"].append({"step": "compile_tb", "rc": rc, "seconds": round(dt, 2)})
    if rc != 0:
        log("COMPILE FAILED; see build/sim/compile.log")
        print(out[-4000:])
        overall_ok = False
        write_report(summary, overall_ok)
        return 1
    log(f"compile OK ({dt:.1f}s)")

    # ---- 2. scenarios ----------------------------------------------------
    for sid, name, desc in SCENARIOS:
        log(f"running scenario {sid} {name}: {desc}")
        rc, out, dt = run_cmd(
            ["vvp", os.path.join("build", "tb_xfer.vvp"), f"+SCEN={sid}"],
            os.path.join(SIMDIR, f"scen{sid}_{name}.log"), timeout=300)
        # Keep the canonical name logs too (the shell loop used scen<id>.log).
        with open(os.path.join(SIMDIR, f"scen{sid}.log"), "w", encoding="utf-8") as f:
            f.write(out)
        m = RESULT_RE.search(out)
        result = m.group(2) if m else "NO_RESULT"
        n_fail = len(FAIL_RE.findall(out))
        n_ok = len(re.findall(r"CHECK OK", out))
        metric = {}
        mm = METRIC_RE.search(out)
        if mm:
            for k, v in KV_RE.findall(mm.group(1)):
                metric[k] = int(v)
            summary["metrics"][name] = metric
        ok = (rc == 0 and result == "PASS" and n_fail == 0)
        overall_ok = overall_ok and ok
        row = {"id": sid, "name": name, "desc": desc, "rc": rc,
               "result": result, "checks_ok": n_ok, "checks_failed": n_fail,
               "seconds": round(dt, 2), "metric": metric}
        summary["scenarios"].append(row)
        log(f"  -> {result} checks_ok={n_ok} failed={n_fail} rc={rc} "
            f"({dt:.1f}s)" + (f" metric={metric}" if metric else ""))
        if not ok:
            print("\n".join(line for line in out.splitlines()
                            if "CHECK FAIL" in line or "FATAL" in line or
                            "WATCHDOG" in line)[:4000])

    # ---- 2b. storage primitive unit test (concurrent alloc+remove etc.) --
    unit_compile = ["iverilog", "-g2005", "-Wall", "-o",
                    os.path.join("build", "tb_hold_unit.vvp"),
                    "rtl/hold_table.v", "sim/tb_hold_unit.v"]
    rc_uc, out_uc, dt_uc = run_cmd(unit_compile,
                                   os.path.join(SIMDIR, "compile_unit.log"), 180)
    unit_row = {"step": "unit_hold_dedup", "compile_rc": rc_uc,
                "seconds": round(dt_uc, 2)}
    unit_ok = rc_uc == 0
    if unit_ok:
        rc_u, out_u, dt_u = run_cmd(
            ["vvp", os.path.join("build", "tb_hold_unit.vvp")],
            os.path.join(SIMDIR, "unit_hold.log"), 120)
        n_unit_ok = len(re.findall(r"UNIT CHECK OK", out_u))
        n_unit_fail = len(re.findall(r"UNIT CHECK FAIL", out_u))
        unit_marker = "HOLD_UNIT RESULT PASS" in out_u
        unit_ok = (rc_u == 0 and unit_marker and n_unit_fail == 0)
        unit_row.update({"rc": rc_u, "result": "PASS" if unit_marker else "FAIL",
                         "checks_ok": n_unit_ok, "checks_failed": n_unit_fail,
                         "seconds": round(dt_u, 2), "ok": unit_ok})
        log(f"unit hold/dedup: rc={rc_u} ok={n_unit_ok} fail={n_unit_fail} "
            f"marker={unit_marker} -> {'OK' if unit_ok else 'FAIL'}")
        if not unit_ok:
            print("\n".join(l for l in out_u.splitlines() if "FAIL" in l)[:2000])
    else:
        log("unit test compile FAILED; see build/sim/compile_unit.log")
        print(out_uc[-2000:])
    summary["steps"].append(unit_row)
    overall_ok = overall_ok and unit_ok

    # ---- 3. stock fixture replays --------------------------------------
    for case, expect_records in (("normal", 5), ("boundary", 8)):
        rc, out, dt = run_cmd(["sh", "run.sh", "replay", case],
                              os.path.join(SIMDIR, f"replay_{case}.log"), 180)
        rec = None
        rm = re.search(r"input_records=(\d+)", out)
        if rm:
            rec = int(rm.group(1))
        ok = rc == 0 and rec == expect_records and \
            os.path.isfile(os.path.join(BUILD, "input.vcd"))
        overall_ok = overall_ok and ok
        summary["steps"].append({"step": f"replay_{case}", "rc": rc,
                                 "records": rec, "expected": expect_records,
                                 "ok": ok, "seconds": round(dt, 2)})
        log(f"stock replay {case}: rc={rc} records={rec} (expect {expect_records}) -> {'OK' if ok else 'FAIL'}")

    # ---- 4. synthesis of the real product top via run.sh ---------------
    if skip_synth:
        log("synthesis skipped (--skip-synth)")
        summary["steps"].append({"step": "synth_product", "skipped": True})
    else:
        synth_cmd = ["sh", "run.sh", "synth", "xfer_guard_top"] + RTL_FILES
        log("synthesizing xfer_guard_top via run.sh (may take a few minutes)...")
        rc, out, dt = run_cmd(synth_cmd, os.path.join(BUILD, "synth_runner.log"), 900)
        netlist = os.path.join(BUILD, "netlist.json")
        synth_info = {"rc": rc, "seconds": round(dt, 2), "netlist": os.path.isfile(netlist)}
        if os.path.isfile(netlist):
            try:
                with open(netlist, encoding="utf-8") as f:
                    j = json.load(f)
                top = j["modules"].get("xfer_guard_top", {})
                synth_info["modules"] = sorted(j["modules"].keys())
                synth_info["top_cell_count"] = len(top.get("cells", {}))
                synth_info["top_port_count"] = len(top.get("ports", {}))
            except Exception as exc:
                synth_info["json_error"] = str(exc)
        log(f"synth: rc={rc} ({dt:.1f}s) netlist={synth_info['netlist']} "
            f"top_cells={synth_info.get('top_cell_count')}")
        # run.sh writes build/synth.log; surface fatal lines.
        synth_log = os.path.join(BUILD, "synth.log")
        if os.path.isfile(synth_log):
            with open(synth_log, encoding="utf-8", errors="replace") as f:
                slog = f.read()
            synth_info["latch_assert_ok"] = "Assertion failed" not in slog
            synth_info["check_assert_ok"] = "Assertion failed" not in slog
        ok = rc == 0 and synth_info["netlist"] and synth_info.get("latch_assert_ok", False)
        overall_ok = overall_ok and ok
        synth_info["ok"] = ok
        summary["steps"].append({"step": "synth_product", **synth_info})
        if not ok:
            log("SYNTHESIS FAILED; tail of build/synth.log:")
            if os.path.isfile(synth_log):
                print("\n".join(open(synth_log, errors="replace").read().splitlines()[-25:]))

    summary["finished_utc"] = datetime.now(timezone.utc).isoformat()
    summary["overall_pass"] = overall_ok
    with open(os.path.join(BUILD, "metrics.json"), "w", encoding="utf-8") as f:
        json.dump(summary, f, indent=2, ensure_ascii=False)
    write_report(summary, overall_ok)
    log("OVERALL: " + ("PASS" if overall_ok else "FAIL"))
    return 0 if overall_ok else 1


def write_report(summary, overall_ok):
    lines = []
    lines.append("# Cross-platform transfer controller — verification report")
    lines.append("")
    lines.append(f"Generated: {summary['finished_utc'] if 'finished_utc' in summary else summary['started_utc']}")
    lines.append("")
    lines.append(f"**Overall: {'PASS' if overall_ok else 'FAIL'}**")
    lines.append("")
    lines.append("## Toolchain")
    lines.append("")
    lines.append("| Tool | Version |")
    lines.append("|---|---|")
    for k, v in summary.get("tools", {}).items():
        lines.append(f"| `{k}` | {v} |")
    lines.append("")
    lines.append("## Self-checking scenarios")
    lines.append("")
    lines.append("| ID | Scenario | What it checks | Result | Checks OK | Checks failed | s |")
    lines.append("|---:|---|---|---|---:|---:|---:|")
    for s in summary["scenarios"]:
        lines.append(f"| {s['id']} | `{s['name']}` | {s['desc']} | "
                     f"{s['result']} (rc={s['rc']}) | {s['checks_ok']} | "
                     f"{s['checks_failed']} | {s['seconds']} |")
    lines.append("")
    if summary.get("metrics"):
        lines.append("## High-frequency measurement (same input)")
        lines.append("")
        hf = summary["metrics"].get("hf", {})
        if hf:
            lines.append("The scenario-7 stream is one continuous back-to-back input "
                         "(3 setup beats + 16 transfer applications + 256 overlap events), "
                         "one beat per cycle.")
            lines.append("")
            lines.append("| Metric | Value |")
            lines.append("|---|---:|")
            lines.append(f"| input beats (`total_beats`) | {hf.get('total_beats', '—')} |")
            lines.append(f"| accepted beats (`accepted`) | {hf.get('accepted', '—')} |")
            lines.append(f"| burst cycles (`cycles`) | {hf.get('cycles', '—')} |")
            lines.append(f"| cycles with `ing_ready` low (`ready_low_cycles`) | {hf.get('ready_low_cycles', '—')} |")
            lines.append(f"| **max in-flight state (`max_inflight`)** | **{hf.get('max_inflight', '—')}** |")
            lines.append(f"| max generations tracked (`max_xfer_used`) | {hf.get('max_xfer_used', '—')} |")
            lines.append(f"| max pending-boundary holds (`max_pend`) | {hf.get('max_pend', '—')} |")
            lines.append(f"| max overlap-decision holds (`max_ov`) | {hf.get('max_ov', '—')} |")
            lines.append(f"| overflow drops (`drop`) | {hf.get('drop', '—')} |")
            rate = None
            if hf.get("cycles"):
                rate = hf.get("accepted", 0) / hf["cycles"]
            lines.append(f"| measured receive rate | {rate:.3f} events/cycle |" if rate is not None else "")
            lines.append("")
    lines.append("## Fixture replay and synthesis")
    lines.append("")
    lines.append("| Step | Result | Detail |")
    lines.append("|---|---|---|")
    for st in summary["steps"]:
        if st.get("skipped"):
            lines.append(f"| {st['step']} | SKIPPED | --skip-synth |")
        elif st["step"].startswith("replay_"):
            lines.append(f"| {st['step']} | {'OK' if st.get('ok') else 'FAIL'} | "
                         f"rc={st['rc']}, records={st.get('records')}/{st.get('expected')} |")
        elif st["step"] == "synth_product":
            lines.append(f"| synth xfer_guard_top | {'OK' if st.get('ok') else 'FAIL'} | "
                         f"rc={st['rc']}, {st.get('seconds')}s, "
                         f"top cells={st.get('top_cell_count')}, "
                         f"latch assert ok={st.get('latch_assert_ok')} |")
        elif st["step"] == "unit_hold_dedup":
            lines.append(f"| unit hold/dedup primitives | "
                         f"{'OK' if st.get('ok') else 'FAIL'} | "
                         f"result={st.get('result')}, checks="
                         f"{st.get('checks_ok')} ok/{st.get('checks_failed')} fail |")
        else:
            lines.append(f"| {st['step']} | rc={st.get('rc')} | {st.get('seconds')}s |")
    lines.append("")
    lines.append("## Reproduce")
    lines.append("")
    lines.append("```sh")
    lines.append("sh verify.sh            # compile + all sims + fixture replay + Yosys synth + report")
    lines.append("sh run.sh replay normal # original neutral fixture trace replay")
    lines.append("sh run.sh synth xfer_guard_top \\")
    lines.append("  rtl/biz_timebase.v rtl/hold_table.v rtl/xfer_table.v rtl/xfer_guard_top.v")
    lines.append("```")
    lines.append("")
    with open(os.path.join(BUILD, "VERIFY_REPORT.md"), "w", encoding="utf-8") as f:
        f.write("\n".join(lines))


if __name__ == "__main__":
    sys.exit(main())

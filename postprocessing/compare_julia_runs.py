"""
Compare outputs from two ReEDS runs (Julia or GAMS).

Reads the standard CSV outputs written by ReEDS_Julia/src/io/writers.jl and
produces a side-by-side comparison of key decision variables across all solve years.

Usage
-----
    python postprocessing/compare_julia_runs.py <run_a> <run_b> [options]

    run_a, run_b : paths to run directories (e.g. runs/v20260317_ND_small)
                   OR to inputs_case directories — the script searches both.

Options
-------
    --labels A B   : display names for each run (default: directory basenames)
    --out PATH     : write comparison CSV to PATH (default: prints to stdout only)
    --tol FLOAT    : flag differences larger than this fraction (default: 0.01 = 1%)

Examples
--------
    # Compare two Julia runs
    python postprocessing/compare_julia_runs.py \\
        runs/v20260317_ND_small_julia \\
        runs/v20260317_ND_small

    # With custom labels and CSV output
    python postprocessing/compare_julia_runs.py \\
        runs/v20260317_ND_small_julia \\
        runs/v20260317_ND_small \\
        --labels "Julia (trivial)" "Julia (fixed)" \\
        --out /tmp/run_comparison.csv
"""

import argparse
import os
import sys
from pathlib import Path

import pandas as pd
import numpy as np


# ─────────────────────────────────────────────────────────────────────────────
# Helpers
# ─────────────────────────────────────────────────────────────────────────────

def find_outputs_dir(run_path: Path) -> Path | None:
    """Return the outputs/ directory for a run, regardless of how path was given."""
    candidates = [
        run_path / "outputs",
        run_path.parent / "outputs",   # if run_path is inputs_case/
    ]
    for c in candidates:
        if c.is_dir():
            return c
    return None


def load_all_years(outputs_dir: Path, filename: str) -> pd.DataFrame:
    """
    Concatenate <filename> from every year sub-directory.

    Julia writes to  outputs/<year>/<year>/<filename>.csv
    Augur writes to  outputs/<year>/<filename>.csv  (different structure).
    GAMS writes to   outputs/<filename>.csv (all years in one flat CSV).
    All are tried in order of likelihood.
    """
    frames = []

    # Try GAMS structure first: outputs/cap.csv (already contains all years)
    gams_flat = outputs_dir / filename
    if gams_flat.is_file():
        df = pd.read_csv(gams_flat)
        return df  # Already has all years, no need to iterate

    # Fall back to Julia/Augur nested structure
    for year_dir in sorted(outputs_dir.iterdir()):
        if not year_dir.is_dir():
            continue
        # Try nested: outputs/2010/2010/cap.csv
        nested = year_dir / year_dir.name / filename
        if nested.is_file():
            df = pd.read_csv(nested)
            frames.append(df)
            continue
        # Try flat: outputs/2010/cap.csv
        flat = year_dir / filename
        if flat.is_file():
            df = pd.read_csv(flat)
            frames.append(df)

    return pd.concat(frames, ignore_index=True) if frames else pd.DataFrame()


def load_solve_metadata(outputs_dir: Path) -> pd.DataFrame:
    # Try GAMS/Julia root structure: outputs/solve_metadata.csv
    p = outputs_dir / "solve_metadata.csv"
    if p.is_file():
        return pd.read_csv(p)

    # Fall back to Julia per-year structure: outputs/YEAR/solve_metadata.csv
    frames = []
    for year_dir in sorted(outputs_dir.iterdir()):
        if not year_dir.is_dir():
            continue
        # Try nested: outputs/2010/2010/solve_metadata.csv
        nested = year_dir / year_dir.name / "solve_metadata.csv"
        if nested.is_file():
            df = pd.read_csv(nested)
            frames.append(df)
            continue
        # Try flat: outputs/2010/solve_metadata.csv
        flat = year_dir / "solve_metadata.csv"
        if flat.is_file():
            df = pd.read_csv(flat)
            frames.append(df)

    return pd.concat(frames, ignore_index=True) if frames else pd.DataFrame()


# ─────────────────────────────────────────────────────────────────────────────
# Per-variable comparison builders
# ─────────────────────────────────────────────────────────────────────────────

def compare_scalar_by_year(df_a: pd.DataFrame, df_b: pd.DataFrame,
                            value_col: str, label_a: str, label_b: str,
                            group_cols: list[str] | None = None) -> pd.DataFrame:
    """
    Aggregate `value_col` by year (and optionally by `group_cols`),
    then join the two runs side by side.
    Only merges on columns that exist in both dataframes.
    """
    if df_a.empty and df_b.empty:
        return pd.DataFrame()

    agg_cols = (group_cols or []) + ["t"]

    def _agg(df):
        if df.empty or value_col not in df.columns:
            return pd.DataFrame(columns=agg_cols + [value_col])
        cols = [c for c in agg_cols if c in df.columns]
        return df.groupby(cols)[value_col].sum().reset_index()

    a = _agg(df_a).rename(columns={value_col: label_a})
    b = _agg(df_b).rename(columns={value_col: label_b})

    # Only merge on columns that exist in both dataframes
    key = [c for c in agg_cols if c in a.columns and c in b.columns]
    if not key:
        # If no common key, can't merge meaningfully
        return pd.DataFrame()

    merged = pd.merge(a, b, on=key, how="outer").sort_values(key)

    merged["diff"] = merged[label_b].fillna(0) - merged[label_a].fillna(0)
    denom = pd.to_numeric(merged[label_a], errors="coerce").abs().replace(0, np.nan)
    merged["pct_diff"] = np.round(
        pd.to_numeric(merged["diff"], errors="coerce") / denom * 100, 2
    )

    return merged


def compare_metadata(df_a: pd.DataFrame, df_b: pd.DataFrame,
                      label_a: str, label_b: str) -> pd.DataFrame:
    if df_a.empty and df_b.empty:
        return pd.DataFrame()

    def _prep(df, lbl):
        if df.empty:
            return pd.DataFrame(columns=["year", f"obj_{lbl}", f"solve_s_{lbl}"])

        # Try to find year column (could be named 'year' or 't')
        if "year" in df.columns:
            year_col = "year"
        elif "t" in df.columns:
            year_col = "t"
        else:
            # No year column found, return empty
            return pd.DataFrame(columns=["year", f"obj_{lbl}", f"solve_s_{lbl}"])

        # Try to find objective column
        obj_col = "objective_M" if "objective_M" in df.columns else None

        # Try to find solve time column
        time_col = "inv_solve_s" if "inv_solve_s" in df.columns else None

        if obj_col or time_col:
            # Group by year and take latest (if timestamp exists) or just the values
            if "timestamp" in df.columns:
                latest = df.sort_values("timestamp").groupby(year_col).last().reset_index()
            else:
                latest = df.groupby(year_col).last().reset_index()

            result = latest[[year_col]].copy()
            if obj_col:
                result[f"obj_{lbl}"] = latest[obj_col].values
            else:
                result[f"obj_{lbl}"] = np.nan
            if time_col:
                result[f"solve_s_{lbl}"] = latest[time_col].values
            else:
                result[f"solve_s_{lbl}"] = np.nan

            result = result.rename(columns={year_col: "year"})
            return result
        else:
            return pd.DataFrame(columns=["year", f"obj_{lbl}", f"solve_s_{lbl}"])

    a = _prep(df_a, label_a)
    b = _prep(df_b, label_b)

    if a.empty and b.empty:
        return pd.DataFrame()

    merged = pd.merge(a, b, on="year", how="outer").sort_values("year")
    if f"obj_{label_a}" in merged.columns and f"obj_{label_b}" in merged.columns:
        merged["obj_diff"] = merged[f"obj_{label_b}"].fillna(0) - merged[f"obj_{label_a}"].fillna(0)
    return merged


# ─────────────────────────────────────────────────────────────────────────────
# Print helpers
# ─────────────────────────────────────────────────────────────────────────────

def _section(title: str):
    width = 72
    print(f"\n{'━' * width}")
    print(f"  {title}")
    print(f"{'━' * width}")


def _print_df(df: pd.DataFrame, tol: float, flag_col: str | None = None):
    if df.empty:
        print("  (no data)")
        return
    fdf = df.copy()
    if flag_col and flag_col in fdf.columns:
        fdf["!"] = fdf[flag_col].abs().apply(
            lambda v: "⚠" if (not np.isnan(v) and v > tol * 100) else ""
        )
    with pd.option_context("display.max_rows", 200, "display.max_columns", 20,
                           "display.width", 120, "display.float_format", "{:.4g}".format):
        print(fdf.to_string(index=False))


# ─────────────────────────────────────────────────────────────────────────────
# Main
# ─────────────────────────────────────────────────────────────────────────────

def main():
    parser = argparse.ArgumentParser(
        description="Compare two ReEDS Julia run outputs.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=__doc__,
    )
    parser.add_argument("run_a", help="Path to first run directory")
    parser.add_argument("run_b", help="Path to second run directory")
    parser.add_argument("--labels", nargs=2, metavar=("A", "B"),
                        help="Display names for each run")
    parser.add_argument("--out", metavar="PATH",
                        help="Write full comparison to CSV (one sheet per variable)")
    parser.add_argument("--tol", type=float, default=0.01,
                        help="Flag differences larger than this fraction (default 0.01 = 1%%)")
    args = parser.parse_args()

    path_a = Path(args.run_a)
    path_b = Path(args.run_b)

    label_a = (args.labels[0] if args.labels else path_a.name)
    label_b = (args.labels[1] if args.labels else path_b.name)

    out_a = find_outputs_dir(path_a)
    out_b = find_outputs_dir(path_b)

    if out_a is None:
        print(f"ERROR: cannot find outputs/ under {path_a}", file=sys.stderr)
        print(f"  Checked: {path_a / 'outputs'} and {path_a.parent / 'outputs'}", file=sys.stderr)
        sys.exit(1)
    if out_b is None:
        print(f"ERROR: cannot find outputs/ under {path_b}", file=sys.stderr)
        print(f"  Checked: {path_b / 'outputs'} and {path_b.parent / 'outputs'}", file=sys.stderr)
        sys.exit(1)

    print(f"\nRun A : {out_a}  [{label_a}]")
    print(f"Run B : {out_b}  [{label_b}]")
    print(f"Tol   : >{args.tol*100:.1f}% flagged with ⚠")

    all_sheets = {}

    # ── Solve metadata ────────────────────────────────────────────────────────
    _section("Objective value & solve time")
    meta_a = load_solve_metadata(out_a)
    meta_b = load_solve_metadata(out_b)
    cmp_meta = compare_metadata(meta_a, meta_b, label_a, label_b)
    _print_df(cmp_meta, args.tol, flag_col=None)
    all_sheets["metadata"] = cmp_meta

    # ── Installed capacity (GW) ────────────────────────────────────────────────
    _section("Installed capacity by year — total GW (cap.csv)")
    cap_a = load_all_years(out_a, "cap.csv")
    cap_b = load_all_years(out_b, "cap.csv")
    cmp_cap_total = compare_scalar_by_year(cap_a, cap_b, "Value", label_a, label_b)
    _print_df(cmp_cap_total, args.tol, flag_col="pct_diff")
    all_sheets["cap_total_GW"] = cmp_cap_total

    _section("Installed capacity by tech & year — GW (cap.csv)")
    cmp_cap_tech = compare_scalar_by_year(cap_a, cap_b, "Value", label_a, label_b,
                                           group_cols=["i"])
    _print_df(cmp_cap_tech, args.tol, flag_col="pct_diff")
    all_sheets["cap_by_tech_GW"] = cmp_cap_tech

    # ── Annual generation (GWh) ────────────────────────────────────────────────
    _section("Annual generation by year — total GWh (gen_ivrt.csv)")
    gen_a = load_all_years(out_a, "gen_ivrt.csv")
    gen_b = load_all_years(out_b, "gen_ivrt.csv")
    cmp_gen_total = compare_scalar_by_year(gen_a, gen_b, "Value", label_a, label_b)
    _print_df(cmp_gen_total, args.tol, flag_col="pct_diff")
    all_sheets["gen_total_GWh"] = cmp_gen_total

    _section("Annual generation by tech & year — GWh (gen_ivrt.csv)")
    cmp_gen_tech = compare_scalar_by_year(gen_a, gen_b, "Value", label_a, label_b,
                                           group_cols=["i"])
    _print_df(cmp_gen_tech, args.tol, flag_col="pct_diff")
    all_sheets["gen_by_tech_GWh"] = cmp_gen_tech

    # ── Transmission capacity (GW) ─────────────────────────────────────────────
    _section("Transmission capacity by year — total GW (captran.csv)")
    tran_a = load_all_years(out_a, "captran.csv")
    tran_b = load_all_years(out_b, "captran.csv")
    cmp_tran = compare_scalar_by_year(tran_a, tran_b, "Value", label_a, label_b)
    _print_df(cmp_tran, args.tol, flag_col="pct_diff")
    all_sheets["captran_total_GW"] = cmp_tran

    # ── New investment (GW) ────────────────────────────────────────────────────
    _section("New capacity investment by tech & year — GW (cap_new_ivrt.csv)")
    inv_a = load_all_years(out_a, "cap_new_ivrt.csv")
    inv_b = load_all_years(out_b, "cap_new_ivrt.csv")
    cmp_inv = compare_scalar_by_year(inv_a, inv_b, "Value", label_a, label_b,
                                      group_cols=["i"])
    _print_df(cmp_inv, args.tol, flag_col="pct_diff")
    all_sheets["new_cap_by_tech_GW"] = cmp_inv

    # ── Emissions ──────────────────────────────────────────────────────────────
    _section("National emissions by year (emit_nat.csv)")
    emit_a = load_all_years(out_a, "emit_nat.csv")
    emit_b = load_all_years(out_b, "emit_nat.csv")
    cmp_emit = compare_scalar_by_year(emit_a, emit_b, "Value", label_a, label_b,
                                       group_cols=["e"])
    _print_df(cmp_emit, args.tol, flag_col="pct_diff")
    all_sheets["emissions"] = cmp_emit

    # ── Summary of large discrepancies ────────────────────────────────────────
    _section("Summary: variables with >1% difference in any year")
    flagged = []
    for sheet, df in all_sheets.items():
        if df.empty or "pct_diff" not in df.columns:
            continue
        bad = df[df["pct_diff"].abs() > args.tol * 100]
        if not bad.empty:
            flagged.append(f"  {sheet}: {len(bad)} row(s) differ by >{args.tol*100:.0f}%")
    if flagged:
        print("\n".join(flagged))
    else:
        print("  All variables match within tolerance.")

    # ── Optional CSV output ────────────────────────────────────────────────────
    if args.out:
        out_path = Path(args.out)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        with pd.ExcelWriter(out_path) if str(out_path).endswith(".xlsx") \
                else open(out_path, "w") as f:
            if str(out_path).endswith(".xlsx"):
                for sheet, df in all_sheets.items():
                    df.to_excel(f, sheet_name=sheet[:31], index=False)
            else:
                # Write all sheets as a single CSV with section headers
                import io
                buf = io.StringIO()
                for sheet, df in all_sheets.items():
                    buf.write(f"\n### {sheet}\n")
                    df.to_csv(buf, index=False)
                out_path.write_text(buf.getvalue())
        print(f"\nComparison written to {out_path}")


if __name__ == "__main__":
    main()

## ReEDS 2.0
**Regional Energy Deployment System (ReEDS) Model**


[![CI](https://github.nrel.gov/ReEDS/ReEDS-2.0/actions/workflows/python-app.yaml/badge.svg)](https://github.nrel.gov/ReEDS/ReEDS-2.0/actions/workflows/python-app.yaml)
[![Documentation](https://img.shields.io/badge/Documentation-view%20online-0a7f5e?logo=readthedocs&logoColor=white&labelColor=555)](https://natlabrockies.github.io/ReEDS-2.0)
![Static Badge](https://img.shields.io/badge/python-3.11-blue)
![GitHub License](https://img.shields.io/github/license/natlabrockies/ReEDS-2.0)
[![DOI](https://zenodo.org/badge/189060033.svg)](https://doi.org/10.5281/zenodo.16943302)

</br>
</br>

This GitHub repository contains the source code for NLR's ReEDS model.
The ReEDS model source code is available at no cost from the National Laboratory of the Rockies.
The ReEDS model can be downloaded or cloned from [https://github.com/NatLabRockies/ReEDS-2.0](https://github.com/NatLabRockies/ReEDS-2.0).

**For more information about the model, see the [open source ReEDS-2.0 Documentation](https://NatLabRockies.github.io/ReEDS-2.0).**

ReEDS training videos are available on the [NLR Learning YouTube channel](https://youtube.com/playlist?list=PLmIn8Hncs7bG558qNlmz2QbKhsv7QCKiC&si=NgGBaL_MxNcYiIEX).



<a name="Introduction"></a>

## Introduction

[ReEDS](https://www.nrel.gov/analysis/reeds/) is a capacity planning and dispatch model for the U.S. electricity system.

As NLR's flagship long-term power sector model, ReEDS has served as the primary analytic tool for [many studies](https://natlabrockies.github.io/ReEDS-2.0/publications.html) of electricity sector research questions.
Example model results are available in the [Scenario Viewer](https://scenarioviewer.nrel.gov/).




<a name="Software"></a>

## Quick-start guide

ReEDS is written in [Python](https://www.python.org/) and [Julia](https://julialang.org/), both free and open-source.
No GAMS license is required.

### 1. Install prerequisites

- **Anaconda** (Python): <https://www.anaconda.com/download/success>
- **Julia**: <https://julialang.org/downloads/>

### 2. Clone the repository

```bash
git clone https://github.com/NatLabRockies/ReEDS-2.0.git
cd ReEDS-2.0
```

### 3. Set up the Python environment

```bash
conda env create -f environment.yml
conda activate reeds2
```

### 4. Set up the Julia environment

```bash
julia --project=ReEDS_Julia -e 'using Pkg; Pkg.instantiate()'
```

This downloads [HiGHS](https://highs.dev/) (the open-source LP/MIP solver) and all other Julia dependencies automatically. No solver license is needed.

### 5. Run a test case

Cases are configured via `cases_*.csv` files in the repository root. The `cases_small.csv` file contains a minimal North Dakota test case suitable for verifying your installation.

**Step 1** — preprocess inputs (Python):

```bash
conda activate reeds2
python runbatch.py --cases_suffix small --BatchName v$(date +%Y%m%d)
```

The `--cases_suffix` argument selects `cases_<suffix>.csv` (e.g., `small` → `cases_small.csv`).
`--BatchName` sets the prefix for the run directory created under `runs/`.
This creates `runs/<BatchName>_<casename>/inputs_case/` with all preprocessed input files.

**Step 2** — run the optimization (Julia):

```bash
julia --project=ReEDS_Julia -e '
    using ReEDS
    simulate("runs/<casename>/inputs_case"; output_dir="runs/<casename>/outputs")
'
```

Or from Julia interactively:

```julia
using ReEDS
simulate("runs/<casename>/inputs_case"; output_dir="runs/<casename>/outputs")
```

Replace `<casename>` with the case name defined in your `cases_*.csv` file (e.g., `v20260101_ND_test`).




<a name="Contact"></a>

## Contact Us

If you have comments and/or questions, you can contact the ReEDS team at [ReEDS.Inquiries@nrel.gov](mailto:ReEDS.Inquiries@nrel.gov) or post a question on the [discussion pages](https://github.com/NatLabRockies/ReEDS-2.0/discussions).

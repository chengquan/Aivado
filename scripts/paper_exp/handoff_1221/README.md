# Experiment drivers: multi-accelerator branch and bound

`region_bnb_gen/run_benchmarks.py` generates the multi-accelerator instances of `formal/dse/region/` and runs the
region-level branch and bound (`lake exe regionbnb`, `regionbnb_stress`) on them: exhaustive search against
search plus tree checking, for design spaces of growing size.

```
export AIVADO_EXP_WORK=<a working directory>     # everything is written here
cd formal && lake build regionbnb regionbnb_stress && cd ..
python scripts/paper_exp/handoff_1221/region_bnb_gen/run_benchmarks.py
```

The result is `$AIVADO_EXP_WORK/out/region_bnb_scaling.json`. Timing numbers depend on the machine; run it
when the machine is idle. `_paths.py` holds the paths (the Lean tools run in WSL when the script is started
on Windows); `compare_results.py <a.json> <b.json>` compares two result files and counts machine-dependent
fields (times, speed-ups, paths) separately.

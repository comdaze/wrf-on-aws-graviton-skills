#!/usr/bin/env python3
"""Write namelist.input for the Matthew case from WRF's em_real template.
usage: make_namelist.py <template namelist.input> <output> <met_em file>"""
import re
import subprocess
import sys

template, output, met_em = sys.argv[1:4]
header = subprocess.run(["ncdump", "-h", met_em], check=True, capture_output=True, text=True).stdout
levels = re.search(r"num_metgrid_levels = (\d+)", header).group(1)
soil = re.search(r":NUM_METGRID_SOIL_LEVELS = (\d+)", header).group(1)

overrides = {
    "run_days": "0", "run_hours": "48", "run_minutes": "0", "run_seconds": "0",
    "start_year": "2016", "start_month": "10", "start_day": "06", "start_hour": "00",
    "start_minute": "00", "start_second": "00",
    "end_year": "2016", "end_month": "10", "end_day": "08", "end_hour": "00",
    "end_minute": "00", "end_second": "00",
    "interval_seconds": "21600", "input_from_file": ".true.",
    "history_interval": "180", "frames_per_outfile": "1000",
    "restart": ".false.", "restart_interval": "7200",
    "time_step": "150", "max_dom": "1", "e_we": "91", "e_sn": "100",
    "num_metgrid_levels": levels, "num_metgrid_soil_levels": soil,
    "dx": "27000", "dy": "27000",
}
seen = set()
out = []
for line in open(template):
    m = re.match(r"^(\s*)(\w+)(\s*)=", line)
    if m and m.group(2) in overrides:
        key = m.group(2)
        seen.add(key)
        out.append(f"{m.group(1)}{key}{m.group(3)}= {overrides[key]},\n")
    else:
        out.append(line)
missing = set(overrides) - seen - {"start_minute", "start_second", "end_minute", "end_second", "run_minutes", "run_seconds"}
if missing:
    sys.exit(f"template lacks: {sorted(missing)}")
open(output, "w").writelines(out)
print(f"namelist.input written: num_metgrid_levels={levels} num_metgrid_soil_levels={soil}")

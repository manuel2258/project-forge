forge worker for Windows
========================

Install, update and what a job on this machine can reach: docs/design/worker-windows.md in the forge
repository. In short:

 1. Install Git for Windows (with Git LFS) and Claude Code's native build for the user the worker runs as.
 2. Unzip this archive to C:\forge, so that C:\forge\forge-worker\forge-worker.cmd exists.
 3. Download worker.env from forge's Machines page (New machine) and put it in C:\forge, next to the
    forge-worker folder. To limit the cores the worker and its jobs may use, add FORGE_CORES=4 (or
    another number) to it.
 4. Run selftest.cmd. Every line must say ok; paste the output into the ticket if one does not.
 5. Put a shortcut to forge-worker.cmd in shell:startup (Win+R, shell:startup). Run it once now.

To update: close the worker's window, replace the forge-worker folder with the new one, run selftest.cmd,
start forge-worker.cmd. The platform never updates this machine.

This build is checked against the sha256 forge's Machines page shows next to its download. It is not
signed.

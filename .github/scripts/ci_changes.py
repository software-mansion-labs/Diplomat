"""Which CI jobs a pull request needs, from the paths it changes.

    ci_changes.py < paths     paths separated by NUL or newline
    ci_changes.py --all       every job, for a push or a manual run

Prints `<job>=true|false` per job of ci.yml, for $GITHUB_OUTPUT, and on stderr
which jobs each path needs. A job is needed when a path falls under one of its
INPUTS: its own package plus everything outside it that its build or tests read.
A path under .github/, or under nothing below, needs every job.
"""

import sys

CORE = "packages/diplomat-core/"
UI = "packages/diplomat-ui/"
MACOS = "packages/diplomat-platform/macos/"
LINUX = "packages/diplomat-platform/linux/"
RUNTIME = "packages/diplomat-runtime/"
DAEMON_CORE = "packages/daemon-core/"
ALLOCATOR = "packages/device-allocator/"
REMOTE = "packages/remote-machines/"
NETWORK = "packages/diplomacy-network/"
SZPONT = "packages/szpont/"
SZPONT_NPM = "packages/szpont-npm/"
# AllocatorSetupTest and test_devices_screen.py check its README exists; the
# allocator job runs the agfleet provider against its daemon.
EXAMPLES = "docs/examples/"
VOLUME_SH = "scripts/full-volume.sh"
VOLUME_PY = "scripts/full_volume.py"

# The macOS app's self-tests and renders resolve the Node packages beside it in
# the checkout (NodePackage.packageDir) and can run their installers.
NODE = [DAEMON_CORE, ALLOCATOR, REMOTE, NETWORK]
# The Linux suite reads the macOS, UI and core sources, the core's fixtures and the
# Node packages' sources, and runs some of that Node code. docs/ too: a test that
# pins a doc's prose to the code has to run when the doc changes.
PYTEST = [CORE, UI, MACOS, LINUX, RUNTIME, *NODE, "docs/", VOLUME_SH, VOLUME_PY]

INPUTS = {
    "swift-macos": [CORE, UI, MACOS, *NODE, EXAMPLES, VOLUME_SH],
    "swift-core-linux": [CORE],
    "core-bin-linux": PYTEST,
    "python-linux": PYTEST,
    # test_launcher.py pins the npm twin's version and repository URL.
    "szpont": [SZPONT, SZPONT_NPM],
    "szpont-npm": [SZPONT, SZPONT_NPM],
    # readings.js reads the memory floors from the core's config.json.
    "node-device-allocator": [ALLOCATOR, DAEMON_CORE, EXAMPLES, VOLUME_SH, CORE + "assets/config.json"],
    "node-remote-machines": [REMOTE, DAEMON_CORE],
    "node-diplomacy-network": [NETWORK, DAEMON_CORE],
}

# Read by no job: the top-level prose, and the VM test that is run by hand.
UNREAD = ["README.md", ".gitignore", "scripts/vm/", "scripts/macos-vm-test.sh"]


def under(path, prefixes):
    return any(path == p or (p.endswith("/") and path.startswith(p)) for p in prefixes)


def needed(path):
    if path.startswith(".github/"):
        return set(INPUTS)
    jobs = {job for job, inputs in INPUTS.items() if under(path, inputs)}
    if not jobs and not under(path, UNREAD):
        return set(INPUTS)
    return jobs


def main():
    if sys.argv[1:] == ["--all"]:
        run = set(INPUTS)
    elif sys.argv[1:]:
        sys.exit(__doc__)
    else:
        run = set()
        for path in sys.stdin.read().replace("\0", "\n").splitlines():
            if path:
                jobs = needed(path)
                print(f"{path}: {' '.join(sorted(jobs)) or '-'}", file=sys.stderr)
                run |= jobs
    for job in INPUTS:
        print(f"{job}={'true' if job in run else 'false'}")


if __name__ == "__main__":
    main()

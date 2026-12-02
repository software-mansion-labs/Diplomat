"""Sets each tracked file under the given paths to an mtime derived from its content.

    content_mtimes.py <path>...

SwiftPM rebuilds a source whose mtime differs from the one it last compiled, and
a fresh checkout stamps every file with the time of the checkout. Derived from
the blob id instead, an unchanged file keeps its mtime from one checkout to the
next, so a restored .build recompiles only what changed.
"""

import os
import subprocess
import sys

listing = subprocess.run(["git", "ls-files", "--stage", "-z", "--", *sys.argv[1:]],
                         capture_output=True, check=True).stdout
for entry in filter(None, listing.split(b"\0")):
    meta, path = entry.split(b"\t", 1)
    stamp = 946684800 + int(meta.split()[1][:7], 16)
    os.utime(path, (stamp, stamp), follow_symlinks=False)

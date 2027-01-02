// The path to start node by, for what outlives the node now running: a registration on
// disk, or a server still up when node is upgraded under it.

import fs from 'node:fs';

/// `node`, or for Homebrew's the link that follows its upgrades. `process.execPath` is
/// the real path, <prefix>/Cellar/<formula>/<version>/bin/node, which `brew upgrade`
/// deletes; <prefix>/opt/<formula> is a link to whichever version is installed.
export function lastingNode(node) {
  const linked = node.replace(/\/Cellar\/([^/]+)\/[^/]+\/bin\/node$/, '/opt/$1/bin/node');
  return fs.existsSync(linked) ? linked : node;
}

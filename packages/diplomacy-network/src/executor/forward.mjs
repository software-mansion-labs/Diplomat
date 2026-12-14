// Inside a job's container: one loopback listener per forward, each connection a CONNECT
// to <name>.forward.dn through the broker under the job's own token - the token is what
// keeps a forward this job's and no other container's.
// usage: node forward.mjs <env file> <name>...   with DN_PROXY in the environment

import fs from 'node:fs';
import net from 'node:net';

const [envFile, ...names] = process.argv.slice(2);
const proxy = new URL(process.env.DN_PROXY);
const auth = Buffer.from(`${decodeURIComponent(proxy.username)}:${decodeURIComponent(proxy.password)}`).toString('base64');

// A connection the broker refused or left unanswered is ended, and what the tool still sends
// dropped until it ends too, or this long on: closed with the tool's bytes unread, it is reset.
const LINGER_MS = 10 * 1000;

function listen(name) {
  return new Promise((resolve, reject) => {
    const server = net.createServer((conn) => {
      const up = net.connect({ host: proxy.hostname, port: Number(proxy.port) });
      let open = false;
      for (const s of [conn, up]) s.on('error', () => {});
      conn.on('close', () => up.destroy());
      up.on('close', () => {
        if (open) return conn.destroy();
        conn.end();
        conn.resume();
        setTimeout(() => conn.destroy(), LINGER_MS).unref();
        return undefined;
      });
      up.write(`CONNECT ${name}.forward.dn:1 HTTP/1.1\r\nHost: ${name}.forward.dn:1\r\nProxy-Authorization: Basic ${auth}\r\n\r\n`);
      let head = Buffer.alloc(0);
      const answer = (chunk) => {
        head = Buffer.concat([head, chunk]);
        const end = head.indexOf('\r\n\r\n');
        if (end < 0) return;
        up.off('data', answer);
        if (!/^HTTP\/1\.[01] 200 /.test(head.toString('latin1', 0, 13))) return up.destroy();
        open = true;
        if (head.length > end + 4) conn.write(head.subarray(end + 4));
        up.pipe(conn);
        conn.pipe(up);
      };
      up.on('data', answer);
    });
    server.once('error', reject);
    server.listen(0, '127.0.0.1', () => resolve(server.address().port));
  });
}

const lines = [];
for (const name of names) {
  const at = `127.0.0.1:${await listen(name)}`;
  lines.push(name === 'adb' ? `export ADB_SERVER_SOCKET=tcp:${at}` : `export DN_FORWARD_${name.toUpperCase().replace(/[^A-Z0-9]/g, '_')}=${at}`);
}
fs.writeFileSync(`${envFile}.tmp`, `${lines.join('\n')}\n`);
fs.renameSync(`${envFile}.tmp`, envFile);

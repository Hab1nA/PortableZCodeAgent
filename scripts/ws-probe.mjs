#!/usr/bin/env node
// Minimal WebSocket probe for ttyd.
//
// ttyd's browser client opens /ws with subprotocol "tty" and sends an auth
// JSON frame first. The WHATWG WebSocket API cannot set an Origin header,
// so this probe uses node:http directly to exercise ttyd -O as well.
//
// usage:
//   ws-probe.mjs <ws-url> <auth-token> open [origin]
//   ws-probe.mjs <ws-url> <auth-token> reject [origin]    # expect rejection
//   ws-probe.mjs <ws-url> <auth-token> both [origin]      # first must win, second must be rejected
//
// exit 0 on the expected outcome, 1 otherwise.

import http from "node:http";
import crypto from "node:crypto";

const [urlArg, token = "", mode = "open", originArg] = process.argv.slice(2);
if (!urlArg) {
  console.error("usage: ws-probe.mjs <ws-url> <auth-token> <open|reject|both> [origin]");
  process.exit(2);
}

const wsUrl = new URL(urlArg);
const origin = originArg ?? `http://${wsUrl.host}`;

function frame(opcode, payload) {
  const len = payload.length;
  let header;
  if (len < 126) {
    header = Buffer.from([0x80 | opcode, 0x80 | len]);
  } else if (len < 65536) {
    header = Buffer.alloc(4);
    header[0] = 0x80 | opcode;
    header[1] = 0x80 | 126;
    header.writeUInt16BE(len, 2);
  } else {
    header = Buffer.alloc(10);
    header[0] = 0x80 | opcode;
    header[1] = 0x80 | 127;
    header.writeBigUInt64BE(BigInt(len), 2);
  }
  const mask = crypto.randomBytes(4);
  const masked = Buffer.alloc(len);
  for (let i = 0; i < len; i++) masked[i] = payload[i] ^ mask[i % 4];
  return Buffer.concat([header, mask, masked]);
}

function connect() {
  return new Promise((resolve, reject) => {
    const key = crypto.randomBytes(16).toString("base64");
    const req = http.request({
      hostname: wsUrl.hostname,
      port: wsUrl.port || 80,
      path: wsUrl.pathname + wsUrl.search,
      headers: {
        Connection: "Upgrade",
        Upgrade: "websocket",
        "Sec-WebSocket-Key": key,
        "Sec-WebSocket-Version": "13",
        "Sec-WebSocket-Protocol": "tty",
        Origin: origin,
      },
    });
    req.on("upgrade", (_res, socket) => {
      socket.on("data", () => {});
      const auth = Buffer.from(JSON.stringify({ AuthToken: token, columns: 80, rows: 24 }));
      socket.write(frame(0x1, auth));
      resolve(socket);
    });
    req.on("response", (res) => {
      res.resume();
      reject(new Error(`no upgrade: HTTP ${res.statusCode}`));
    });
    req.on("error", reject);
    req.end();
  });
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function main() {
  if (mode === "open") {
    const socket = await connect();
    await sleep(400);
    socket.end();
    console.log("OPEN");
    return 0;
  }
  if (mode === "reject") {
    try {
      const socket = await connect();
      await sleep(600);
      socket.destroy();
      console.error("unexpected upgrade");
      return 1;
    } catch (err) {
      console.log(`REJECTED (${err.message})`);
      return 0;
    }
  }
  if (mode === "hold") {
    const socket = await connect();
    console.log("OPEN");
    const stop = () => {
      socket.end();
      setTimeout(() => process.exit(0), 100);
    };
    process.on("SIGTERM", stop);
    process.on("SIGINT", stop);
    socket.on("close", () => process.exit(0));
    await new Promise(() => {});
  }
  if (mode === "both") {
    const first = await connect();
    await sleep(400);
    let secondRejected = false;
    try {
      const second = await connect();
      await sleep(600);
      second.destroy();
    } catch {
      secondRejected = true;
    }
    first.end();
    if (!secondRejected) {
      console.error("second client was not rejected");
      return 1;
    }
    console.log("FIRST_OPEN_SECOND_REJECTED");
    return 0;
  }
  console.error(`unknown mode: ${mode}`);
  return 2;
}

main().then((code) => process.exit(code)).catch((err) => {
  console.error(err.message);
  process.exit(1);
});

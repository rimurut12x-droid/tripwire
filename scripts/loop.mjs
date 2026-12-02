#!/usr/bin/env node
// Runs live Tripwire loops on testnet and measures full-loop latency.
//
//   node scripts/loop.mjs panic [runs]     panic on one chain -> freeze on the other -> recover (alternating chains)
//   node scripts/loop.mjs velocity         withdraw on both chains -> cross-chain limit trips -> both frozen -> recover
//
// Every loop records: origin tx, Lasna reactive tx, destination callback tx, on-chain timestamps,
// and wall-clock milliseconds from "origin tx sent" to "destination event visible over RPC".
// Results are appended to deployments/loops.json.
import { execFileSync } from "node:child_process";
import { readFileSync, writeFileSync, existsSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const dep = JSON.parse(readFileSync(join(root, "deployments/testnet.json"), "utf8"));
const env = (f) =>
  Object.fromEntries(
    readFileSync(join(root, ".secrets", f), "utf8")
      .split("\n")
      .filter(Boolean)
      .map((l) => l.split("=")),
  );
const OWNER_KEY = env("deployer.env").PRIVATE_KEY;
const RECOVERY_KEY = env("recovery.env").RECOVERY_KEY;
const LASNA = "https://lasna-rpc.rnk.dev/";

const topic = (sig) => execFileSync("cast", ["keccak", sig]).toString().trim();
const T = {
  Panic: topic("Panic(uint256,address,uint8,uint64,uint256)"),
  Outflow: topic("Outflow(address,address,uint256)"),
  Recovered: topic("Recovered(address,uint256)"),
  Frozen: topic("Frozen(uint256,uint256,address,uint8,uint64,uint64)"),
  RecoveryApplied: topic("RecoveryApplied(address,uint256,uint256)"),
  PanicRelayed: topic("PanicRelayed(uint256,uint256,address,uint256)"),
  VelocityTripped: topic("VelocityTripped(uint256,uint256,uint256)"),
  RecoveryRelayed: topic("RecoveryRelayed(address,uint256,uint256,uint256)"),
};

async function rpc(url, method, params) {
  for (let i = 0; ; i++) {
    try {
      const r = await fetch(url, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
      });
      const j = await r.json();
      if (j.error) throw new Error(JSON.stringify(j.error));
      return j.result;
    } catch (e) {
      if (i > 5) throw e;
      await sleep(300);
    }
  }
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const hex = (n) => "0x" + n.toString(16);
const pad = (v) => "0x" + BigInt(v).toString(16).padStart(64, "0");

function send(url, key, to, sig, ...args) {
  try {
    return execFileSync("cast", ["send", "--async", "--rpc-url", url, "--private-key", key, to, sig, ...args], {
      stdio: ["ignore", "pipe", "pipe"],
    })
      .toString()
      .trim();
  } catch (e) {
    // rethrow without the command line, which contains the key
    const msg = (e.stderr?.toString() ?? "").split(key).join("<key>").trim();
    throw new Error(`cast send ${sig} on ${url} failed: ${msg}`);
  }
}

async function receipt(url, hash) {
  for (;;) {
    const r = await rpc(url, "eth_getTransactionReceipt", [hash]);
    if (r) {
      if (r.status !== "0x1") throw new Error(`tx reverted ${hash}`);
      return r;
    }
    await sleep(150);
  }
}

async function blockTs(url, bn) {
  const b = await rpc(url, "eth_getBlockByNumber", [bn, false]);
  return Number(b.timestamp);
}

// poll for the first log matching address/topics, starting from `from`
async function waitLog(url, address, topics, from, timeoutMs = 120000) {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    const logs = await rpc(url, "eth_getLogs", [{ address, topics, fromBlock: from, toBlock: "latest" }]);
    if (logs.length) return { log: logs[0], seenAt: Date.now() };
    await sleep(200);
  }
  throw new Error(`timeout waiting for ${topics[0]} on ${address}`);
}

const head = async (url) => rpc(url, "eth_blockNumber", []);

async function loopPanic(src, dst) {
  const [dstFrom, lasnaFrom] = [await head(dst.rpc), await head(LASNA)];
  const t0 = Date.now();
  const originTx = send(src.rpc, OWNER_KEY, src.address, "panic()");
  const rc = await receipt(src.rpc, originTx);
  const tOriginSeen = Date.now();
  const panicLog = rc.logs.find((l) => l.topics[0] === T.Panic);
  const panicId = panicLog.topics[1];
  const [relayed, frozen] = await Promise.all([
    waitLog(LASNA, dep.reactive.address, [T.PanicRelayed, panicId], lasnaFrom),
    waitLog(dst.rpc, dst.address, [T.Frozen, panicId], dstFrom),
  ]);
  const out = {
    kind: "panic",
    route: `${src.name} -> Lasna -> ${dst.name}`,
    panicId,
    originTx,
    reactiveTx: relayed.log.transactionHash,
    callbackTx: frozen.log.transactionHash,
    originBlockTs: await blockTs(src.rpc, rc.blockNumber),
    reactiveBlockTs: await blockTs(LASNA, relayed.log.blockNumber),
    destBlockTs: await blockTs(dst.rpc, frozen.log.blockNumber),
    wallMs: {
      sendToOriginReceipt: tOriginSeen - t0,
      originReceiptToDestVisible: frozen.seenAt - tOriginSeen,
      sendToDestVisible: frozen.seenAt - t0,
    },
  };
  out.chainSeconds = out.destBlockTs - out.originBlockTs;
  return out;
}

async function loopRecover(src, dst) {
  const [dstFrom, lasnaFrom] = [await head(dst.rpc), await head(LASNA)];
  const t0 = Date.now();
  const originTx = send(src.rpc, RECOVERY_KEY, src.address, "recover(address)", dep.owner);
  const rc = await receipt(src.rpc, originTx);
  const tOriginSeen = Date.now();
  const rec = rc.logs.find((l) => l.topics[0] === T.Recovered);
  const [relayed, applied] = await Promise.all([
    waitLog(LASNA, dep.reactive.address, [T.RecoveryRelayed, rec.topics[1], rec.topics[2]], lasnaFrom),
    waitLog(dst.rpc, dst.address, [T.RecoveryApplied, rec.topics[1], rec.topics[2]], dstFrom),
  ]);
  const out = {
    kind: "recovery",
    route: `${src.name} -> Lasna -> ${dst.name}`,
    epoch: Number(rec.topics[2]),
    originTx,
    reactiveTx: relayed.log.transactionHash,
    callbackTx: applied.log.transactionHash,
    originBlockTs: await blockTs(src.rpc, rc.blockNumber),
    reactiveBlockTs: await blockTs(LASNA, relayed.log.blockNumber),
    destBlockTs: await blockTs(dst.rpc, applied.log.blockNumber),
    wallMs: {
      sendToOriginReceipt: tOriginSeen - t0,
      originReceiptToDestVisible: applied.seenAt - tOriginSeen,
      sendToDestVisible: applied.seenAt - t0,
    },
  };
  out.chainSeconds = out.destBlockTs - out.originBlockTs;
  return out;
}

async function loopVelocity() {
  const [a, b] = dep.vaults;
  const amount = (BigInt(dep.limitWei) * 6n) / 10n; // 60% of the limit per chain, 120% in total
  const froms = await Promise.all([head(a.rpc), head(b.rpc), head(LASNA)]);
  const t0 = Date.now();
  const txA = send(a.rpc, OWNER_KEY, a.address, "withdrawETH(address,uint256)", dep.owner, amount.toString());
  await receipt(a.rpc, txA);
  const txB = send(b.rpc, OWNER_KEY, b.address, "withdrawETH(address,uint256)", dep.owner, amount.toString());
  const rcB = await receipt(b.rpc, txB);
  const tOriginSeen = Date.now();
  const trip = await waitLog(LASNA, dep.reactive.address, [T.VelocityTripped], froms[2]);
  const panicId = trip.log.topics[1];
  const [fa, fb] = await Promise.all([
    waitLog(a.rpc, a.address, [T.Frozen, panicId], froms[0]),
    waitLog(b.rpc, b.address, [T.Frozen, panicId], froms[1]),
  ]);
  const originBlockTs = await blockTs(b.rpc, rcB.blockNumber);
  const out = {
    kind: "velocity",
    route: `${a.name} + ${b.name} outflows -> Lasna -> both`,
    panicId,
    originTxs: [txA, txB],
    reactiveTx: trip.log.transactionHash,
    callbackTxs: [fa.log.transactionHash, fb.log.transactionHash],
    originBlockTs,
    reactiveBlockTs: await blockTs(LASNA, trip.log.blockNumber),
    destBlockTs: [await blockTs(a.rpc, fa.log.blockNumber), await blockTs(b.rpc, fb.log.blockNumber)],
    wallMs: {
      secondOutflowReceiptToBothFrozen: Math.max(fa.seenAt, fb.seenAt) - tOriginSeen,
      firstSendToBothFrozen: Math.max(fa.seenAt, fb.seenAt) - t0,
    },
  };
  out.chainSeconds = Math.max(...out.destBlockTs) - originBlockTs;
  return out;
}

function save(entry) {
  const p = join(root, "deployments/loops.json");
  const all = existsSync(p) ? JSON.parse(readFileSync(p, "utf8")) : [];
  all.push({ at: new Date().toISOString(), ...entry });
  writeFileSync(p, JSON.stringify(all, null, 2) + "\n");
  console.log(JSON.stringify(entry, null, 2));
}

const [mode = "panic", runsArg = "1"] = process.argv.slice(2);
const [A, B] = dep.vaults;
if (mode === "panic") {
  for (let i = 0; i < Number(runsArg); i++) {
    const [src, dst] = i % 2 ? [B, A] : [A, B];
    save(await loopPanic(src, dst));
    // recovery from the frozen remote chain unfreezes both
    save(await loopRecover(dst, src));
  }
} else if (mode === "velocity") {
  save(await loopVelocity());
  save(await loopRecover(A, B));
} else {
  console.error("usage: loop.mjs panic [runs] | velocity");
  process.exit(1);
}

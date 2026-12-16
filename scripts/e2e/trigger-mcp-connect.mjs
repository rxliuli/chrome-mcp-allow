#!/usr/bin/env node
// Spawns `chrome-devtools-mcp --autoConnect` over stdio, runs the MCP initialize handshake
// plus `tools/call list_pages`, and writes a JSON result file. The child MCP server is
// always killed explicitly (it can otherwise outlive this script on timeout).
//
// Usage: node trigger-mcp-connect.mjs <result.json> [timeoutMs]
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const [resultPath, timeoutRaw] = process.argv.slice(2);
const timeoutMs = Number(timeoutRaw || '10000');
if (!resultPath) {
    console.error('usage: trigger-mcp-connect.mjs <result.json> [timeoutMs]');
    process.exit(2);
}

const startedAt = Date.now();
let child = null;
let finished = false;
let stderrText = '';

function writeResult(payload) {
    try {
        fs.writeFileSync(
            resultPath,
            JSON.stringify({ elapsedMs: Date.now() - startedAt, ...payload }, null, 2) + '\n',
        );
    } catch (error) {
        console.error('failed to write result file:', error?.message || String(error));
    }
}

function killChild() {
    if (!child || child.exitCode !== null || child.signalCode !== null) return;
    try {
        child.kill('SIGKILL');
    } catch {}
}

function finish(ok, payload) {
    if (finished) return;
    finished = true;
    writeResult({ ok, ...payload });
    killChild();
    setTimeout(() => process.exit(ok ? 0 : 1), 80);
}

function terminated() {
    killChild();
    if (!finished) {
        finished = true;
        writeResult({ ok: false, error: 'terminated', stderrTail: stderrText.slice(-1000) });
    }
    process.exit(1);
}
process.on('SIGTERM', terminated);
process.on('SIGINT', terminated);

function resolveMcpBinary() {
    const candidates = [];
    if (process.env.MCP_BIN) candidates.push(process.env.MCP_BIN);
    candidates.push(
        path.join(
            os.homedir(),
            '.npm/_npx/15c61037b1978c83/node_modules/chrome-devtools-mcp/out/Default/gen/src/bin/chrome-devtools-mcp.js',
        ),
    );
    const npxRoot = path.join(os.homedir(), '.npm/_npx');
    try {
        for (const entry of fs.readdirSync(npxRoot)) {
            candidates.push(
                path.join(
                    npxRoot,
                    entry,
                    'node_modules/chrome-devtools-mcp/out/Default/gen/src/bin/chrome-devtools-mcp.js',
                ),
            );
        }
    } catch {}
    return (
        candidates.find((candidate) => {
            try {
                return fs.statSync(candidate).isFile();
            } catch {
                return false;
            }
        }) || null
    );
}

const mcpBin = resolveMcpBinary();
if (!mcpBin) {
    finish(false, { error: 'mcp-bin-not-found' });
} else {
    const mcpArgs = [mcpBin, '--autoConnect'];
    if (process.env.CHROME_CHANNEL) {
        mcpArgs.push(`--channel=${process.env.CHROME_CHANNEL}`);
    }
    child = spawn(process.execPath, mcpArgs, {
        stdio: ['pipe', 'pipe', 'pipe'],
    });
    child.stderr.on('data', (chunk) => {
        stderrText += chunk.toString();
    });
    child.on('error', (error) => {
        finish(false, { error: 'spawn-failed', detail: error?.message || String(error) });
    });
    child.on('exit', (code, signal) => {
        if (!finished) {
            finish(false, {
                error: 'child-exited',
                code,
                signal,
                stderrTail: stderrText.slice(-1500),
            });
        }
    });

    let buffer = '';
    const pending = new Map();
    let nextId = 1;
    child.stdout.on('data', (chunk) => {
        buffer += chunk.toString();
        let newlineIndex;
        while ((newlineIndex = buffer.indexOf('\n')) >= 0) {
            const line = buffer.slice(0, newlineIndex).trim();
            buffer = buffer.slice(newlineIndex + 1);
            if (!line) continue;
            let message;
            try {
                message = JSON.parse(line);
            } catch {
                continue;
            }
            if (message.id && pending.has(message.id)) {
                pending.get(message.id)(message);
                pending.delete(message.id);
            }
        }
    });

    function send(method, params) {
        const id = nextId++;
        child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id, method, params }) + '\n');
        return new Promise((resolve) => pending.set(id, resolve));
    }

    const timer = setTimeout(() => {
        finish(false, { error: 'timeout', stderrTail: stderrText.slice(-1500) });
    }, timeoutMs);

    (async () => {
        try {
            const init = await send('initialize', {
                protocolVersion: '2025-06-18',
                capabilities: {},
                clientInfo: { name: 'chrome-mcp-allow-e2e', version: '1.0' },
            });
            if (init.error) {
                clearTimeout(timer);
                finish(false, { error: 'initialize-error', detail: JSON.stringify(init.error) });
                return;
            }
            child.stdin.write(
                JSON.stringify({ jsonrpc: '2.0', method: 'notifications/initialized' }) + '\n',
            );
            const call = await send('tools/call', { name: 'list_pages', arguments: {} });
            clearTimeout(timer);
            if (call.error || call.result?.isError) {
                finish(false, {
                    error: 'list-pages-error',
                    detail: JSON.stringify(call.error || call.result).slice(0, 1500),
                });
                return;
            }
            const text = (call.result?.content || [])
                .map((item) => item.text || '')
                .join('\n')
                .slice(0, 800);
            finish(true, { pagesPreview: text });
        } catch (error) {
            clearTimeout(timer);
            finish(false, { error: 'exception', detail: error?.message || String(error) });
        }
    })();
}

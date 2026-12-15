#!/usr/bin/env node
// Spawns a child with the same executable/title shape as chrome-devtools-mcp's node process
// (node binary, process.title = "chrome-devtools-mcp") while keeping this script's own title
// ("node") and ancestry. `ChromeMCPAllow --identity <child_pid>` then derives the expected
// rule with production code for a chain identical to the real trigger's, without connecting
// to Chrome (no prompt is triggered).
import { spawn } from 'node:child_process';

const child = spawn(
    process.execPath,
    ['-e', "process.title = 'chrome-devtools-mcp'; setInterval(() => {}, 1000);"],
    { stdio: 'ignore' },
);
process.stdout.write(`PROBE_CHILD_PID=${child.pid}\n`);

function shutdown() {
    try {
        child.kill('SIGKILL');
    } catch {}
    process.exit(0);
}
process.on('SIGTERM', shutdown);
process.on('SIGINT', shutdown);
setInterval(() => {}, 1000);

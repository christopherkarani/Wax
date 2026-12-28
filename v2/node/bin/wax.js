#!/usr/bin/env node
// Runs the wax command, with everything that comes in and goes out.
import { spawn } from "node:child_process";
import { command } from "../command.js";

let wax;
try {
  wax = spawn(command(), process.argv.slice(2), { stdio: "inherit" });
} catch (error) {
  console.error(error.message);
  process.exit(1);
}
// The terminal sends these to both. This one waits for the other to end.
for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"]) process.on(signal, () => wax.kill(signal));
wax.on("error", (error) => {
  console.error(error.message);
  process.exit(1);
});
wax.on("exit", (code, signal) => {
  if (signal === null) process.exit(code);
  process.removeAllListeners(signal);
  process.kill(process.pid, signal);
});

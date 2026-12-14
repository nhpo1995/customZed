#!/usr/bin/env node
const path = require("node:path");
const { spawnSync } = require("node:child_process");

const [command = "help", ...args] = process.argv.slice(2);
const actions = ["update", "try", "accept", "rollback", "launch", "status"];
if (command === "help" || command === "--help") {
  console.log("multitree update | try [folder] | accept | rollback | launch [folder] | status");
} else if (!actions.includes(command) || args.length > (["try", "launch"].includes(command) ? 1 : 0)) {
  console.error("Invalid arguments. Run multitree help.");
  process.exitCode = 2;
} else {
  const script = path.resolve(__dirname, "..", "multitree.ps1");
  const parameters = ["-NoProfile", "-File", script, "-Action", command];
  if (args.length) parameters.push("-Project", path.resolve(args[0]));
  const result = spawnSync("pwsh.exe", parameters, { stdio: "inherit" });
  if (result.error) console.error(result.error.message);
  process.exitCode = result.status ?? 1;
}

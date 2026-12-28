// Makes the packages to publish: this one, and one with the wax command for this kind of computer.
//
//   node scripts/pack.js <folder>
//
// A release needs the second one from every kind of computer in `computers`.
import { execFileSync } from "node:child_process";
import { chmodSync, copyFileSync, cpSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { basename, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { command } from "../command.js";

const computers = ["darwin-arm64", "darwin-x64", "linux-arm64", "linux-x64", "win32-x64"];
const here = fileURLToPath(new URL("..", import.meta.url));
const out = resolve(process.argv[2] ?? "dist");
const own = JSON.parse(readFileSync(join(here, "package.json"), "utf8"));
const { private: _, scripts: __, ...all } = own;

function pack(name, content, copy) {
  const folder = join(out, name);
  rmSync(folder, { recursive: true, force: true });
  mkdirSync(folder, { recursive: true });
  writeFileSync(join(folder, "package.json"), `${JSON.stringify(content, null, 2)}\n`);
  copy(folder);
  const npm = process.platform === "win32" ? "npm.cmd" : "npm";
  execFileSync(npm, ["pack", "--silent", "--pack-destination", out], { cwd: folder, shell: process.platform === "win32" });
  rmSync(folder, { recursive: true, force: true });
}

const optionalDependencies = Object.fromEntries(computers.map((c) => [`${own.name}-${c}`, own.version]));
pack(own.name, { ...all, optionalDependencies }, (folder) => {
  for (const file of [...own.files, "README.md"]) cpSync(join(here, file), join(folder, file), { recursive: true });
});

const { version, license, repository, engines } = own;
const name = `${own.name}-${process.platform}-${process.arch}`;
const description = `The wax command for ${process.platform} on ${process.arch}`;
const computer = { os: [process.platform], cpu: [process.arch] };
pack(name, { name, version, description, license, repository, engines, ...computer }, (folder) => {
  const wax = join(folder, "bin", basename(command()));
  mkdirSync(join(folder, "bin"));
  copyFileSync(command(), wax);
  chmodSync(wax, 0o755);
});

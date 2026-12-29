// Makes the packages to publish: this one, and one with the wax command for one kind of computer.
//
//   node scripts/pack.js <folder> [<kind, such as linux-x64> <license files>...]
//
// Without a kind it is for computers like this one. A release needs the second package for each of `computers`,
// which release/build.py sees to.
import { execFileSync } from "node:child_process";
import { chmodSync, copyFileSync, cpSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { basename, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { command } from "../command.js";

const computers = ["darwin-arm64", "darwin-x64", "linux-arm64", "linux-x64", "win32-arm64", "win32-x64"];
const here = fileURLToPath(new URL("..", import.meta.url));
const [to = "dist", computer = `${process.platform}-${process.arch}`, ...licenses] = process.argv.slice(2);
if (!computers.includes(computer)) throw new Error(`Wax does not run on ${computer}.`);
const out = resolve(to);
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
  // Git may have given it the line ends of this system.
  const text = readFileSync(join(here, "../../LICENSE"), "utf8").replaceAll("\r\n", "\n");
  writeFileSync(join(folder, "LICENSE"), text);
});

const { version, license, repository, engines } = own;
const [system, processor] = computer.split("-");
const name = `${own.name}-${computer}`;
const description = `The wax command for ${system} on ${processor}`;
pack(name, { name, version, description, license, repository, engines, os: [system], cpu: [processor] }, (folder) => {
  const wax = join(folder, "bin", basename(command()));
  mkdirSync(join(folder, "bin"));
  copyFileSync(command(), wax);
  chmodSync(wax, 0o755);
  for (const file of licenses) copyFileSync(file, join(folder, basename(file)));
});

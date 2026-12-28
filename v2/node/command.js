import { existsSync } from "node:fs";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";

const name = process.platform === "win32" ? "wax.exe" : "wax";

/** Where the wax command for this kind of computer is. */
export function command() {
  if (process.env.WAX_COMMAND) return process.env.WAX_COMMAND;
  // npm installs only the package for this kind of computer.
  const own = `waxmcp-${process.platform}-${process.arch}`;
  try {
    return createRequire(import.meta.url).resolve(`${own}/bin/${name}`);
  } catch {}
  // In the repository it is where cargo puts it.
  const built = fileURLToPath(new URL(`../target/release/${name}`, import.meta.url));
  if (existsSync(built)) return built;
  throw new Error(
    `The package ${own} is missing. Either Wax does not run on this kind of computer, or it was installed without optional dependencies.`,
  );
}

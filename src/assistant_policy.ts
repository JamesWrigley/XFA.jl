// A pi extension that keeps the model to the context file. bwrap makes the
// context file's directory writable (a bind of the file alone wouldn't follow
// the GUI's saves, which rename a new file over it), so this blocks:
// - edit and write anywhere but the context file, including the assistant
//   directory, where pi would load a written extension at its next start;
// - read of anything else in the context file's directory.
// Paths are resolved like pi does and then through symlinks, and the call is
// given the resolved path, so it runs on exactly what was checked.

import { realpathSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, isAbsolute, join, resolve, sep } from "node:path";

export default function (pi: any) {
	const contextPath = realpathSync(process.env.XFA_CONTEXT_PATH!);
	const contextDir = dirname(contextPath);

	// Through symlinks, also for a path that doesn't exist yet
	function canonical(path: string): string {
		try {
			return realpathSync(path);
		} catch {
			const parent = dirname(path);
			return parent === path ? path : join(canonical(parent), basename(path));
		}
	}

	function resolveInput(input: string, cwd: string): string {
		let path = input.replace(/[  -   　]/g, " ");
		if (path.startsWith("@")) {
			path = path.slice(1);
		}
		if (path === "~") {
			path = homedir();
		} else if (path.startsWith("~/")) {
			path = join(homedir(), path.slice(2));
		}
		return canonical(isAbsolute(path) ? resolve(path) : resolve(cwd, path));
	}

	pi.on("tool_call", async (event: any, ctx: any) => {
		const name = event.toolName;
		if (name !== "read" && name !== "edit" && name !== "write") {
			return undefined;
		}

		const path = resolveInput(String(event.input.path), ctx.cwd);
		if (path === contextPath) {
			event.input.path = contextPath;
			return undefined;
		}
		if (name !== "read") {
			return { block: true, reason: `Only the context file (${contextPath}) may be changed.` };
		}
		if (path.startsWith(contextDir + sep)) {
			return { block: true, reason: `Only the context file may be read in ${contextDir}.` };
		}
		event.input.path = path;
		return undefined;
	});
}

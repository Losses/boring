// CLI command executor for the driver probes.
//
// Boundary (packages/test/README.md): bin/ drives one test run; this module
// only spawns a program and returns/raises its observable outcome. It decides
// no verdict; the callers assert on the returned output.
export type CommandResult = { code: number; output: string };

/** Runs the program and returns its exit code and output, whatever the exit code. */
export function commandOutcome(program: string, args: string[], env: NodeJS.ProcessEnv = process.env, cwd: string = process.cwd()): CommandResult {
  const result = Bun.spawnSync([program, ...args], {
    cwd,
    env,
    stdout: "pipe",
    stderr: "pipe",
  });
  return { code: result.exitCode, output: result.stdout.toString() + result.stderr.toString() };
}

/** Runs the program and raises when it exits with a nonzero code. */
export function command(program: string, args: string[], env: NodeJS.ProcessEnv = process.env, cwd: string = process.cwd()): CommandResult {
  const result = commandOutcome(program, args, env, cwd);
  if (result.code !== 0) {
    throw new Error(`${program} ${args.join(" ")} failed (${result.code}):
${result.output}`);
  }
  return result;
}

// `othermouse __kernel` refuses to run model code outside its Seatbelt sandbox. The bundled binary
// is signed by our team, so the driver's peer check would let an unsandboxed copy in: anyone with a shell could
// start one and feed it JavaScript. Node cannot call sandbox_check(), so the kernel probes what the sandbox denies.
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";

const denied = (e: unknown) => (e as NodeJS.ErrnoException)?.code === "EPERM";

/** Null when the sandbox is in force (macOS), else why the kernel must not start. */
export async function sandboxRefusal(home = os.homedir(), platform = process.platform): Promise<string | null> {
  if (platform !== "darwin") return null; // Linux: private token-gated driver instead
  const support = path.join(home, "Library", "Application Support", "tcu");
  // 1. Writing tcu state must be denied (the probe file's parent has to exist for the denial to show).
  try {
    mkdirSync(support, { recursive: true });
  } catch (e) {
    if (!denied(e)) return `cannot check the sandbox (${(e as Error).message})`;
  }
  const probe = path.join(support, `.kernel-probe-${process.pid}`);
  try {
    writeFileSync(probe, "");
    rmSync(probe, { force: true });
    return "the kernel only runs inside its sandbox";
  } catch (e) {
    if (!denied(e)) return `cannot check the sandbox (${(e as Error).message})`;
  }
  // 2. So must reaching the driver socket, whatever profile someone hand-wrote.
  const sock = path.join(support, "ipc", "tcu.sock");
  const reached = await new Promise<boolean>((resolve) => {
    const s = net.connect(sock);
    s.once("connect", () => { s.destroy(); resolve(true); });
    s.once("error", () => resolve(false)); // EPERM under the sandbox; ENOENT/ECONNREFUSED when no driver runs
  });
  return reached ? "the kernel only runs inside its sandbox" : null;
}
